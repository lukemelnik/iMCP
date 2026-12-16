import AppKit
import Foundation
import Envelope
import JSONSchema
import OSLog
import OrderedCollections

private let log = Logger.service("mail")
private let defaultMailDirectoryURL = FileManager.userHomeDirectoryURL.appendingPathComponent("Library/Mail")
private let mailDirectoryBookmarkKey = "me.mattt.iMCP.mailDirectoryBookmark"
private let defaultLimit = 30
private let maximumLimit = 100
private let defaultAttachmentMaxBytes = 25 * 1024 * 1024
private let maxAttachmentMaxBytes = 100 * 1024 * 1024

/// The filters that search, summary and selection share.
let mailFilterProperties: OrderedDictionary<String, JSONSchema> = [
    "sender": .string(description: "Substring of the sender's address or name"),
    "senders": .array(
        description: "More sender substrings; a message matches if any of them, or sender, matches",
        items: .string()
    ),
    "excludeSenders": .array(
        description: "Leave out messages whose sender address or name contains any of these",
        items: .string()
    ),
    "recipient": .string(description: "Substring of any To, Cc or Bcc address"),
    "subject": .string(description: "Subject substring"),
    "subjects": .array(
        description: "More subject substrings; a message matches if any of them, or subject, matches",
        items: .string()
    ),
    "excludeSubjects": .array(
        description: "Leave out messages whose subject contains any of these",
        items: .string()
    ),
    "mailbox": .string(
        description:
            "The @id string from mail_mailboxes_list, for example \"V10:12\". Do not use the url field."
    ),
    "start": .string(
        description:
            "Start of the date range (inclusive). If timezone is omitted, local time is assumed. Date-only uses local midnight.",
        format: .dateTime
    ),
    "end": .string(
        description:
            "End of the date range (exclusive). If timezone is omitted, local time is assumed. A date-only value includes that whole local day.",
        format: .dateTime
    ),
    "isRead": .boolean(description: "If true, fetch read messages; if false, unread; if omitted, fetch all"),
]

/// The ways to name messages that the tools for changes share.
let mailTargetProperties: OrderedDictionary<String, JSONSchema> = [
    "id": .string(description: "Message identifier from mail_messages_search"),
    "ids": .array(
        description: "Up to \(maximumBulkMessages) message identifiers from mail_messages_search",
        items: .string()
    ),
    "selection": .string(description: "The selection from mail_messages_select, or from an unfinished call"),
]
let targetGuidance =
    "Pass one of: id for one message, ids for a list, or selection from mail_messages_select for everything that matches filters. For a list or a selection, one failure does not stop the rest; if the result has pending messages, call again with only the returned selection until none are pending. Make one call at a time."

private let includeTrashProperty: OrderedDictionary<String, JSONSchema> = [
    "includeTrash": .boolean(
        description: "true to include messages in Trash. Not needed when mailbox is a Trash mailbox.",
        default: false
    )
]

final class MailService: NSObject, Service, NSOpenSavePanelDelegate, Sendable {
    static let shared = MailService()

    /// The Mail folder to read when no folder is bookmarked.
    private let mailDirectoryURL: URL

    /// The store for the most recently resolved Mail folder URL.
    /// A store runs one operation at a time, so concurrent reads wait their turn.
    private let currentStore = OSAllocatedUnfairLock<Envelope.Store?>(initialState: nil)

    /// Sends changes to the Mail app.
    let scriptRunner: any MailScriptRunning

    /// The messages that `mail_messages_select` found, until another tool changes them.
    let selections = MailTickets<MailSelection>(lifetime: 60 * 60)

    /// What `mail_messages_trash` moved, to check on later.
    let receipts = MailTickets<[TrashedMail]>(lifetime: 24 * 60 * 60)

    /// Whether a call is changing messages in Mail now.
    let bulkCallIsRunning = OSAllocatedUnfairLock(initialState: false)
    /// The last listing of each mailbox that messages moved to.
    let listings = OSAllocatedUnfairLock<[MailDestination: MailboxListing]>(initialState: [:])

    /// Sends one-click unsubscribe requests.
    let unsubscriber: any MailUnsubscribing

    /// The accounts as the Mail app names them, by identifier in lowercase, after the first time that it answers.
    private let scriptAccounts = OSAllocatedUnfairLock<[String: (name: String, emails: [String])]>(initialState: [:])

    /// Creates a service for a Mail folder.
    /// - Parameters:
    ///   - mailDirectoryURL: The Mail folder to read when no folder is bookmarked.
    ///     The default is `~/Library/Mail`.
    ///   - scriptRunner: Sends changes to the Mail app.
    ///   - unsubscriber: Sends one-click unsubscribe requests.
    init(
        mailDirectoryURL: URL? = nil,
        scriptRunner: any MailScriptRunning = AppleMailScriptRunner(),
        unsubscriber: any MailUnsubscribing = HTTPMailUnsubscriber()
    ) {
        self.scriptRunner = scriptRunner
        self.unsubscriber = unsubscriber
        self.mailDirectoryURL = mailDirectoryURL ?? defaultMailDirectoryURL
    }

    var isActivated: Bool {
        get async {
            let isActivated = canAccessDatabase
            log.debug("Mail service activation status: \(isActivated)")
            return isActivated
        }
    }

    /// Asks for the Mail folder when the index is not readable yet.
    ///
    /// Activation reports failures in an alert and never throws.
    /// `mail_compose` needs no folder access,
    /// so a canceled or denied grant must leave the service on.
    func activate() async throws {
        guard !Task.isCancelled else { return }
        if canAccessDatabase {
            log.debug("Using the Mail index with the current grant")
            return
        }

        log.debug("Opening folder picker for the Mail folder")
        guard let selectedURL = await showFolderPicker() else { return }
        guard !Task.isCancelled else { return }

        do {
            try await withSecurityScopedAccess(selectedURL) { url in
                try await store(for: url).checkAccess()
                try Task.checkCancellation()
                try storeBookmark(for: url)
            }
            log.debug("Granted access to the Mail folder")
        } catch is CancellationError {
            return
        } catch {
            log.error("Mail folder access failed: \(error.localizedDescription)")
            await showAlert(
                title: "Mail reading is unavailable",
                message: MailToolError(underlying: error).localizedDescription + " Composition is still available."
            )
        }
    }

    var tools: [Tool] { return messageTools + bulkTools + unsubscribeTools + actionTools }

    @ToolBuilder private var messageTools: [Tool] {
        Tool(
            name: "mail_mailboxes_list",
            description:
                "List mailboxes in the local Mail index. Use each @id as the mailbox search filter. Includes the account's name and addresses when available. Requires folder access.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Mailboxes",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            let mailboxes = try await self.withStore { store in try await store.mailboxes() }
            let accounts = await self.accountNames()

            log.debug("Successfully listed \(mailboxes.count) mailboxes")
            return [
                "@context": "https://schema.org",
                "@type": "ItemList",
                "itemListElement": Value.array(mailboxes.map { $0.value(accounts: accounts) }),
            ]
        }

        Tool(
            name: "mail_messages_search",
            description:
                "Search local sender, recipient and subject metadata. Different filters combine with AND; newest first. Leaves out messages in Trash unless includeTrash is true or mailbox is a Trash mailbox. Returns matchCount, the total number of matches; to see who sent them, use mail_messages_summary. To get the next page, pass nextCursor as cursor with the same filters. Does not search bodies or download messages. Sync status is unknown; empty results do not prove the server mailbox is empty.",
            inputSchema: .object(
                properties: mailFilterProperties.merging(includeTrashProperty) { $1 }.merging(
                    [
                        "limit": .integer(
                            description: "Maximum messages to return",
                            default: .int(defaultLimit),
                            minimum: 1,
                            maximum: maximumLimit
                        ),
                        "cursor": .string(
                            description: "The nextCursor value from a previous search with the same filters"
                        ),
                    ]
                ) { $1 },
                additionalProperties: false
            ),
            annotations: .init(
                title: "Search Mail",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            log.debug("Starting mail search with arguments: \(arguments)")

            var request = try self.searchRequest(arguments)
            request.limit = try self.argument("limit", in: arguments, as: \.intValue) ?? defaultLimit
            let includesTrash = try self.argument("includeTrash", in: arguments, as: \.boolValue) ?? false
            return try await self.search(request, includesTrash: includesTrash) { snapshot, request in
                let result = try snapshot.search(request)
                return result.value(matchCount: try Self.unlessTimedOut { try snapshot.count(request) })
            }
        }

        Tool(
            name: "mail_messages_summary",
            description:
                "Count the messages that match filters, in total and by sender, without listing them. Use it to find what fills a mailbox. Leaves out messages in Trash unless includeTrash is true or mailbox is a Trash mailbox.",
            inputSchema: .object(
                properties: mailFilterProperties.merging(includeTrashProperty) { $1 }.merging(
                    [
                        "limit": .integer(
                            description: "Maximum senders to return, those with the most messages first",
                            default: 50,
                            minimum: 1,
                            maximum: 200
                        )
                    ]
                ) { $1 },
                additionalProperties: false
            ),
            annotations: .init(title: "Summarize Mail", readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            let limit = try self.argument("limit", in: arguments, as: \.intValue) ?? 50
            guard (1 ... 200).contains(limit) else { throw MailError.invalidArgument("limit must be 1 through 200") }
            let includesTrash = try self.argument("includeTrash", in: arguments, as: \.boolValue) ?? false
            return try await self.search(try self.searchRequest(arguments), includesTrash: includesTrash) {
                snapshot,
                request in
                let count = try snapshot.count(request)
                let senders = try snapshot.senderCounts(request, limit: limit)
                return [
                    "matchCount": .int(count),
                    "senders": .array(
                        senders.map { Self.senderValue(email: $0.address, name: $0.name, count: $0.count) }
                    ),
                    "fromOtherSenders": .int(count - senders.reduce(0) { $0 + $1.count }),
                ]
            }
        }

        Tool(
            name: "mail_messages_read",
            description:
                "Read local MIME content by a returned message identifier. Returns the plain-text body, or text made from the HTML when there is no plain text. Returns the main headers; pass headers \"all\" for the rest. unsubscribe says how to leave a mailing list; mail_unsubscribe does it. If htmlAvailable is true, read again with format \"html\" to get the HTML version, for example when the text only says to view the email in HTML. HTML is returned as labeled data; remote content is never loaded. Attachments are listed without their content; read one with mail_attachment_read and its @id.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description: "Message identifier from mail_messages_search"
                    ),
                    "format": .string(
                        description: "Which body to return: text (default) or html",
                        default: .string("text"),
                        enum: [.string("text"), .string("html")]
                    ),
                    "headers": .string(
                        description:
                            "main (default) for From, To, Cc, Reply-To, Date and Subject, or all, which can be longer than the message",
                        default: .string("main"),
                        enum: [.string("main"), .string("all")]
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Read Mail",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard let id = try self.argument("id", in: arguments, as: \.stringValue),
                let identifier = Envelope.Message.Identifier(id)
            else {
                throw MailError.invalidArgument("id must be an identifier from mail_messages_search")
            }
            let format = try self.argument("format", in: arguments, as: \.stringValue) ?? "text"
            guard ["text", "html"].contains(format) else {
                throw MailError.invalidArgument("format must be text or html")
            }
            let headers = try self.argument("headers", in: arguments, as: \.stringValue) ?? "main"
            guard ["main", "all"].contains(headers) else {
                throw MailError.invalidArgument("headers must be main or all")
            }

            // The store closes its database connection before it reads the message file.
            let content = try await self.withStore { store in
                try await store.readMessage(identifier) { file in
                    try Envelope.Content(emlx: file.data, expectedMessageID: file.message.messageID)
                }
            }
            return try content.value(for: identifier, prefersHTML: format == "html", allHeaders: headers == "all")
        }

        Tool(
            name: "mail_attachment_read",
            description:
                "Read one attachment of an email, by the @id that mail_messages_read lists for it: the file, base64-encoded, with its name, type and size",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The attachment @id from mail_messages_read"),
                    "maxBytes": .integer(
                        description: "Refuse files larger than this",
                        default: .int(defaultAttachmentMaxBytes),
                        minimum: 1,
                        maximum: maxAttachmentMaxBytes
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Read Mail Attachment",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard let id = try self.argument("id", in: arguments, as: \.stringValue),
                let reference = Self.attachmentReference(id)
            else {
                throw MailError.invalidArgument("id must be an attachment @id from mail_messages_read")
            }
            let maxBytes = try self.argument("maxBytes", in: arguments, as: \.intValue) ?? defaultAttachmentMaxBytes
            guard (1 ... maxAttachmentMaxBytes).contains(maxBytes) else {
                throw MailError.invalidArgument("maxBytes must be 1 through \(maxAttachmentMaxBytes)")
            }
            let attachment = try await self.withStore { store in
                try await store.attachment(for: reference.message, at: reference.index, maximumSize: maxBytes)
            }
            var value: [String: Value] = [
                "@type": "MediaObject",
                "@id": .string(id),
                "encodingFormat": .string(attachment.mediaType),
                "contentSize": .int(attachment.data.count),
                "encoding": "base64",
                "content": .string(attachment.data.base64EncodedString()),
            ]
            if let name = attachment.filename { value["name"] = .string(name) }
            return value
        }

        Tool(
            name: "mail_compose",
            description:
                "Open a compose window in the default email app. Does not save or send a message, and cannot choose the sender. To save a draft or send from a chosen address, use mail_draft.",
            inputSchema: .object(
                properties: [
                    "to": .string(
                        description: "Comma-separated recipient addresses"
                    ),
                    "cc": .string(
                        description: "Comma-separated CC addresses"
                    ),
                    "bcc": .string(
                        description: "Comma-separated BCC addresses"
                    ),
                    "subject": .string(),
                    "body": .string(
                        description: "Plain-text body"
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Compose Mail",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: true
            )
        ) { arguments in
            let composition = MailComposition(
                to: try self.argument("to", in: arguments, as: \.stringValue),
                cc: try self.argument("cc", in: arguments, as: \.stringValue),
                bcc: try self.argument("bcc", in: arguments, as: \.stringValue),
                subject: try self.argument("subject", in: arguments, as: \.stringValue),
                body: try self.argument("body", in: arguments, as: \.stringValue)
            )

            log.debug("Opening a compose URL in the default email app")
            try composition.open(using: NSWorkspace.shared.open)

            return [
                "@context": "https://schema.org",
                "@type": "CommunicateAction",
                "description": "Opened the compose URL in the default email app. No message was saved or sent by iMCP.",
            ]
        }
    }

    /// Returns a search request with the filters that the search and preview tools share.
    func searchRequest(_ arguments: [String: Value]) throws -> Envelope.Message.FetchRequest {
        // A misspelled filter must not be ignored, because the rest would match more than the caller meant.
        let known = Set(mailFilterProperties.keys).union(["limit", "cursor", "includeTrash"])
        if let unknown = arguments.keys.filter({ !known.contains($0) }).min() {
            throw MailError.invalidArgument("there is no filter named \(unknown)")
        }
        var request = Envelope.Message.FetchRequest()
        request.sender = try term("sender", in: arguments)
        request.otherSenders = try terms("senders", in: arguments)
        request.excludedSenders = try terms("excludeSenders", in: arguments)
        request.recipient = try term("recipient", in: arguments)
        request.subject = try term("subject", in: arguments)
        request.otherSubjects = try terms("subjects", in: arguments)
        request.excludedSubjects = try terms("excludeSubjects", in: arguments)
        if let mailbox = arguments["mailbox"], !mailbox.isNull {
            request.mailboxID = try mailboxID(from: mailbox)
        }
        if let start = try argument("start", in: arguments, as: \.stringValue) {
            guard let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(fromISO8601String: start) else {
                throw MailError.invalidArgument("start must be an ISO 8601 date")
            }
            request.startDate = Calendar.current.normalizedStartDate(
                from: parsed.date,
                isDateOnly: parsed.isDateOnly
            )
        }
        if let end = try argument("end", in: arguments, as: \.stringValue) {
            guard let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(fromISO8601String: end) else {
                throw MailError.invalidArgument("end must be an ISO 8601 date")
            }
            request.endDate = Calendar.current.normalizedEndDate(
                from: parsed.date,
                isDateOnly: parsed.isDateOnly
            )
        }
        request.isRead = try argument("isRead", in: arguments, as: \.boolValue)
        if let cursor = try argument("cursor", in: arguments, as: \.stringValue) {
            guard let parsed = Envelope.Message.FetchRequest.Cursor(cursor) else {
                throw MailError.invalidArgument("cursor must be a nextCursor value from an earlier result")
            }
            request.cursor = parsed
        }
        return request
    }

    /// Returns a filter's text, or `nil` if it is missing.
    ///
    /// A blank filter is an error: ignoring it would match more than the caller meant.
    private func term(_ name: String, in arguments: [String: Value]) throws -> String? {
        guard let term = try argument(name, in: arguments, as: \.stringValue) else { return nil }
        guard !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MailError.invalidArgument("\(name) must not be blank; leave it out instead")
        }
        return term
    }

    private func terms(_ name: String, in arguments: [String: Value]) throws -> [String] {
        guard let values = try argument(name, in: arguments, as: \.arrayValue) else { return [] }
        guard (1 ... 50).contains(values.count) else {
            throw MailError.invalidArgument("\(name) must have 1 to 50 values; leave it out instead of passing none")
        }
        return try values.map {
            guard let term = $0.stringValue, !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MailError.invalidArgument("\(name) must be a list of text that is not blank")
            }
            return term
        }
    }

    /// Runs queries for a request in one snapshot, without the messages in Trash unless they are asked for.
    private func search(
        _ request: Envelope.Message.FetchRequest,
        includesTrash: Bool,
        _ body: @escaping @Sendable (Envelope.Store.Snapshot, Envelope.Message.FetchRequest) throws -> Value
    ) async throws -> Value {
        try await retryingSearch { store in
            try await store.withSnapshot { snapshot in
                var request = request
                if !includesTrash, request.mailboxID == nil {
                    request.homeMailboxIDs = Set(
                        try snapshot.mailboxes().filter { !Self.isTrash($0.url) }.map(\.id)
                    )
                }
                return try body(snapshot, request)
            }
        }
    }

    /// Runs a search, and runs it once more if it hits the time limit.
    func retryingSearch<T>(_ body: (Envelope.Store) async throws -> T) async throws -> T {
        try await withStore { store in
            do {
                return try await body(store)
            } catch Envelope.MailError.queryTimedOut {
                // After Mail has been idle, the first search can spend its time limit
                // reading the index from disk; one retry finds those pages cached.
                return try await body(store)
            }
        }
    }

    private static func unlessTimedOut<T>(_ body: () throws -> T) throws -> T? {
        do {
            return try body()
        } catch Envelope.MailError.queryTimedOut {
            return nil
        }
    }

    /// Returns the accounts as the Mail app names them, by identifier in lowercase.
    ///
    /// The store does not record them for every account.
    /// A list must not open Mail or ask for permission, so this returns nothing unless Mail can answer at once.
    private func accountNames() async -> [String: (name: String, emails: [String])] {
        let known = scriptAccounts.withLock { $0 }
        guard known.isEmpty, scriptRunner.answersWithoutPrompt else { return known }
        guard let answer = try? await perform(MailActionScript.accounts) else { return [:] }
        var accounts: [String: (name: String, emails: [String])] = [:]
        for line in answer.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3 else { continue }
            accounts[parts[0].lowercased()] = (parts[1], parts[2].split(separator: ",").map(String.init))
        }
        let result = accounts
        scriptAccounts.withLock { $0 = result }
        return result
    }

    /// Returns an optional argument, or throws if it is present with the wrong type.
    func argument<T>(
        _ name: String,
        in arguments: [String: Value],
        as transform: (Value) -> T?
    ) throws -> T? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let result = transform(value) else {
            throw MailError.invalidArgument("\(name) has the wrong type")
        }
        return result
    }

    /// Returns the mailbox identifier from a `mail_mailboxes_list` `@id` string.
    func mailboxID(from value: Value) throws -> Envelope.Mailbox.ID {
        guard let string = value.stringValue, let id = Envelope.Mailbox.ID(string) else {
            throw MailError.invalidArgument(
                "mailbox must be an @id string from mail_mailboxes_list, for example \"V10:12\"; do not use the url field."
            )
        }
        return id
    }

    // MARK: - Database Access

    private var canAccessDatabase: Bool {
        // Status checks must not join Mail's SQLite locking protocol.
        // Schema and journal checks belong to explicit read requests.
        do {
            let root = try resolveBookmarkURL() ?? mailDirectoryURL
            return try withSecurityScopedAccess(root) { root in
                let location = try store(for: root).location()
                return FileManager.default.isReadableFile(atPath: location.indexURL.path)
            }
        } catch {
            return false
        }
    }

    /// Returns the store for a Mail folder URL,
    /// and replaces the current store when the URL changes.
    ///
    /// Envelope recommends a store created from the URL resolved from the bookmark.
    private func store(for root: URL) -> Envelope.Store {
        currentStore.withLock { current in
            if let current, current.root == root {
                return current
            }
            // The default limit of 100 ms is too short to count a large index while the Mac is busy.
            let limits = try? Envelope.Store.Configuration(
                queryTimeLimit: .milliseconds(500),
                snapshotTimeLimit: .seconds(2)
            )
            let store = Envelope.Store(root: root, configuration: limits ?? .default)
            current = store
            return store
        }
    }

    /// Runs an operation on the store inside the grant for the bookmarked folder,
    /// or at the default path when nothing is bookmarked.
    func withStore<T>(_ operation: (Envelope.Store) async throws -> T) async throws -> T {
        do {
            let root = try resolveBookmarkURL() ?? mailDirectoryURL

            // Each store call finishes its database and file work before it returns,
            // so the grant must stay open until the operation returns.
            return try await withSecurityScopedAccess(root) { root in
                try await operation(store(for: root))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MailToolError(underlying: error)
        }
    }

    /// Returns the bookmarked Mail folder, or nil when no bookmark is stored.
    private func resolveBookmarkURL() throws -> URL? {
        guard let bookmarkData = UserDefaults.standard.data(forKey: mailDirectoryBookmarkKey) else {
            return nil
        }

        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            if isStale {
                log.debug("Renewing the stale Mail folder bookmark")
                try withSecurityScopedAccess(url, storeBookmark)
            }
            return url
        } catch {
            log.error("Failed to resolve the Mail folder bookmark: \(error.localizedDescription)")
            throw MailError.accessExpired
        }
    }

    /// Runs an operation inside the security scope of a URL.
    /// URLs without a scope, such as the default path, run the operation as they are.
    private func withSecurityScopedAccess<T>(_ url: URL, _ operation: (URL) throws -> T) rethrows -> T {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        return try operation(url)
    }

    private func withSecurityScopedAccess<T>(
        _ url: URL,
        _ operation: (URL) async throws -> T
    ) async rethrows -> T {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        return try await operation(url)
    }

    private func storeBookmark(for url: URL) throws {
        let bookmarkData = try url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        UserDefaults.standard.set(bookmarkData, forKey: mailDirectoryBookmarkKey)
        log.debug("Successfully created and stored bookmark")
    }

    // MARK: - UI

    /// Returns the selected Mail folder, or nil when the user dismisses the panel.
    @MainActor
    private func showFolderPicker() -> URL? {
        let openPanel = NSOpenPanel()
        openPanel.delegate = self
        openPanel.message =
            "Select ~/Library/Mail to read local mail. If access is canceled or denied, composition stays available."
        openPanel.prompt = "Grant Access"
        openPanel.directoryURL = mailDirectoryURL.deletingLastPathComponent()
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.showsHiddenFiles = true

        guard openPanel.runModal() == .OK, let url = openPanel.url else {
            return nil
        }
        guard isMailDirectory(url) else {
            showAlert(
                title: "Select ~/Library/Mail to enable reading",
                message: "Other folders and exported mail are unsupported. Composition remains available."
            )
            return nil
        }

        return url
    }

    @MainActor
    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    private func isMailDirectory(_ url: URL) -> Bool {
        return url.resolvingSymlinksInPath().path == mailDirectoryURL.resolvingSymlinksInPath().path
    }

    // NSOpenSavePanelDelegate method to constrain the selection to the Mail folder
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        return isMailDirectory(url)
    }
}

enum MailError: LocalizedError, CustomStringConvertible, Equatable {
    case invalidArgument(String)
    case accessExpired
    case folderNotReadable
    case composeFailed

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch self {
        case .invalidArgument(let message):
            return "Invalid argument: \(message)"
        case .accessExpired:
            return "Mail folder access has expired. Switch Mail off and on to select the folder again."
        case .folderNotReadable:
            return
                "Mail folder access is unavailable. Switch Mail off and on to select ~/Library/Mail. Composition remains available."
        case .composeFailed:
            return "The default email app could not open the compose URL."
        }
    }
}

struct MailToolError: LocalizedError, CustomStringConvertible {
    let underlying: any Swift.Error

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch underlying {
        case Envelope.MailError.mailboxNotFound:
            return
                "Invalid argument: mailbox does not exist in the local index. Use a current @id string from mail_mailboxes_list, for example \"V10:12\"; do not use the url field."
        case Envelope.Message.FetchRequest.ValidationError.limitOutOfRange:
            return "Invalid argument: limit must be 1 through 100"
        case Envelope.Message.FetchRequest.ValidationError.invalidDateRange:
            return "Invalid argument: start must be before end"
        case Envelope.MailError.indexNotFound:
            return
                "Mail access is unavailable: no local Envelope Index was found. Switch Mail off and on to select ~/Library/Mail."
        case Envelope.MailError.indexNotReadable:
            return
                "Mail access is unavailable. The index and its live WAL files must be readable. Switch Mail off and on to retry folder access."
        case Envelope.MailError.unsupportedJournalMode:
            return
                "Mail reading is unavailable because the index is not in WAL mode. iMCP will not change Mail's database settings."
        case Envelope.MailError.databaseBusy:
            return "Mail reading is busy. Try again later; iMCP does not wait for database locks."
        case Envelope.MailError.unsupportedMailbox:
            return "Unsupported mailbox storage mapping. Metadata search and composition remain available."
        default:
            return underlying.localizedDescription
        }
    }
}

extension Envelope.Mailbox {
    /// The mailbox as a JSON object for tool output.
    /// - Parameter accounts: The accounts as the Mail app names them, by identifier in lowercase.
    func value(accounts: [String: (name: String, emails: [String])]) -> Value {
        let owner: Value =
            account.map { account in
                let named = accounts[account.id.lowercased()]
                return [
                    "@id": .string(account.id),
                    "name": named.map { .string($0.name) } ?? .null,
                    "email": (account.email ?? named?.emails.first).map(Value.string) ?? .null,
                    "emails": .array((named?.emails ?? account.email.map { [$0] } ?? []).map(Value.string)),
                ]
            } ?? .null
        return [
            "@id": .string(id.description),
            "name": name.map(Value.string) ?? .null,
            "url": url.map(Value.string) ?? .null,
            "account": owner,
        ]
    }
}

extension Envelope.Message {
    /// The record as a JSON object for tool output.
    var value: Value {
        [
            "@id": .string(id.description),
            // The string form of the home mailbox's `Mailbox.ID`, `store:rowID`.
            "mailbox": .string("\(id.store):\(id.mailboxID)"),
            "subject": subject.map(Value.string) ?? .null,
            "sender": [
                "email": sender.map(Value.string) ?? .null,
                "name": senderName.map(Value.string) ?? .null,
            ],
            "isInTrash": .bool(MailService.isTrash(mailboxURL)),
            "dateReceived": .string(date.formatted(.iso8601)),
            "isRead": .bool(isRead),
        ]
    }
}

extension Envelope.Content {
    /// The content as a JSON object for tool output.
    /// - Parameter prefersHTML: Whether to return the HTML body instead of the plain-text one.
    /// - Parameter allHeaders: Whether to return every header instead of the main ones.
    /// - Throws: ``MailError/invalidArgument(_:)`` when HTML is requested and the message has none.
    func value(for identifier: Envelope.Message.Identifier, prefersHTML: Bool = false, allHeaders: Bool = false) throws
        -> Value
    {
        let text: String
        let format: String
        if prefersHTML {
            guard let html else {
                throw MailError.invalidArgument("the message has no HTML body; read it with format text")
            }
            (text, format) = (html, "text/html")
        } else if mediaType == "text/html", let converted = MailHTML.text(from: body) {
            (text, format) = (converted, "text/plain")
        } else {
            (text, format) = (body, mediaType)
        }
        let mainHeaders = ["from", "to", "cc", "reply-to", "date", "subject"]
        let headers = allHeaders ? headers : headers.filter { mainHeaders.contains($0.name.lowercased()) }
        let unsubscribe = MailUnsubscribeOptions(headers: self.headers.map { ($0.name, $0.value) })
        return [
            "@context": "https://schema.org",
            "@type": "EmailMessage",
            "@id": .string(identifier.description),
            "headers": .array(headers.map { ["name": .string($0.name), "value": .string($0.value)] }),
            "text": .string(text),
            "encodingFormat": .string(format),
            "htmlAvailable": .bool(html != nil),
            "unsubscribe": unsubscribe?.value ?? .null,
            "attachment": .array(
                attachments.enumerated().map { index, attachment in
                    attachment.value(id: MailService.attachmentID(message: identifier, index: index))
                }
            ),
        ]
    }
}

extension MailService {
    /// Returns the @id of an attachment: the message identifier, `#`, and the attachment's index.
    static func attachmentID(message: Envelope.Message.Identifier, index: Int) -> String {
        "\(message)#\(index)"
    }

    /// Splits an attachment @id into its message identifier and index.
    static func attachmentReference(_ id: String) -> (message: Envelope.Message.Identifier, index: Int)? {
        guard let separator = id.lastIndex(of: "#"),
            let message = Envelope.Message.Identifier(String(id[..<separator])),
            let index = Int(id[id.index(after: separator)...]), index >= 0
        else { return nil }
        return (message, index)
    }
}

extension Envelope.Content.Attachment {
    /// The attachment as a JSON object for tool output.
    /// - Parameter id: The @id that mail_attachment_read accepts.
    func value(id: String) -> Value {
        [
            "@id": .string(id),
            "name": filename.map(Value.string) ?? .null,
            "encodingFormat": .string(mediaType),
            "isStoredSeparately": .bool(isStoredSeparately),
        ]
    }
}

extension Envelope.Store.SearchResult {
    /// - Parameter matchCount: The total number of matches, or `nil` if counting passed the time limit.
    func value(matchCount: Int?) -> Value {
        var page =
            Self.pageValue(records: records, nextCursor: nextCursor, indexedMessageCount: indexedMessageCount)
            .objectValue ?? [:]
        page["matchCount"] = matchCount.map(Value.int) ?? .null
        return .object(page)
    }

    /// Returns the value of one page of search results.
    ///
    /// When `indexedMessageCount` is `nil`,
    /// the scope count is unavailable because it passed the time limit.
    static func pageValue(
        records: [Envelope.Message],
        nextCursor: Envelope.Message.FetchRequest.Cursor?,
        indexedMessageCount: Int?
    ) -> Value {
        let description: String
        switch indexedMessageCount {
        case 0:
            description =
                "No messages are indexed locally in the selected scope. The mailbox may be empty or Mail may not have indexed it yet. Open Mail to check account sync."
        case nil:
            description =
                "The number of indexed messages in the selected scope could not be counted within the time limit, so the count is unavailable. Sync status and server message counts are unavailable."
        default:
            description =
                "The count covers locally indexed messages in the selected scope before search filters and pagination. Sync status and server message counts are unavailable."
        }
        return [
            "@context": "https://schema.org",
            "@type": "ItemList",
            "itemListElement": .array(records.map(\.value)),
            "nextCursor": nextCursor.map { .string($0.description) } ?? .null,
            "localIndex": [
                "indexedMessageCount": indexedMessageCount.map { Value.int($0) } ?? .null,
                "syncStatus": "unknown",
                "description": .string(description),
            ],
        ]
    }
}

/// A draft that the default email app opens from a `mailto` URL.
struct MailComposition {
    /// Comma-separated recipient addresses.
    var to: String?
    var cc: String?
    var bcc: String?
    var subject: String?
    /// Plain-text body. Line breaks of any kind become CRLF in the URL.
    var body: String?

    var url: URL {
        get throws {
            let forbidden = CharacterSet.controlCharacters.union(.newlines)
            for field in [to, cc, bcc, subject].compactMap({ $0 }) {
                guard !field.unicodeScalars.contains(where: forbidden.contains) else {
                    throw MailError.invalidArgument(
                        "recipients and subject must not contain line breaks or control characters"
                    )
                }
            }

            let body = body?
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\n", with: "\r\n")
            let fields = [("cc", cc), ("bcc", bcc), ("subject", subject), ("body", body)]
                .compactMap { name, value in value.map { name + "=" + Self.encode($0) } }
            let recipients = (to ?? "")
                .split(separator: ",", omittingEmptySubsequences: false)
                .map { Self.encode(String($0)) }
                .joined(separator: ",")

            let query = fields.isEmpty ? "" : "?" + fields.joined(separator: "&")
            guard let url = URL(string: "mailto:" + recipients + query) else {
                throw MailError.composeFailed
            }
            return url
        }
    }

    /// Opens the draft. The opener returns whether an app accepted the URL.
    func open(using opener: (URL) -> Bool) throws {
        guard opener(try url) else {
            throw MailError.composeFailed
        }
    }

    /// Encodes everything but RFC 3986 unreserved characters,
    /// so no part of a field can act as a `mailto` delimiter.
    private static func encode(_ text: String) -> String {
        let unreserved = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
        )
        return text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
}
