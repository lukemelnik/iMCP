import Envelope
import Foundation
import MCP
import os

/// The most messages that one list of identifiers can hold, and the most that one search returns.
let maximumBulkMessages = 100
/// The most messages that one selection can hold.
private let maximumSelectedMessages = 1000
/// How often iMCP looks for the moved messages in their new mailbox, one second apart.
private let confirmationAttempts = 5
/// How long one tool call starts new changes, so that it answers before a client gives up.
private let timeBudget: Duration = .seconds(45)
private let maximumListedSenders = 20
private let maximumListedFailures = 20
private let sampleSize = 20

/// Values that one tool call leaves for a later one, by a ticket that the caller passes back.
///
/// Tickets are only in memory, so they end when iMCP quits.
struct MailTickets<Content: Sendable>: Sendable {
    private let lifetime: TimeInterval
    private let state = OSAllocatedUnfairLock<[String: (content: Content, expires: Date)]>(initialState: [:])

    init(lifetime: TimeInterval) {
        self.lifetime = lifetime
    }

    @discardableResult
    func store(_ content: Content, as ticket: String = UUID().uuidString, now: Date = Date()) -> String {
        state.withLock {
            $0 = $0.filter { $0.value.expires > now }
            $0[ticket] = (content, now.addingTimeInterval(lifetime))
        }
        return ticket
    }

    func read(_ ticket: String, now: Date = Date()) -> Content? {
        state.withLock { $0[ticket] }.flatMap { $0.expires > now ? $0.content : nil }
    }

    /// Changes the content in one step, so that overlapping calls do not lose each other's changes.
    /// The ticket ends when `change` returns `nil`.
    func update(_ ticket: String, now: Date = Date(), _ change: @Sendable (Content?) -> Content?) {
        state.withLock {
            let current = $0[ticket].flatMap { $0.expires > now ? $0.content : nil }
            $0[ticket] = change(current).map { ($0, now.addingTimeInterval(lifetime)) }
        }
    }

    /// Returns the live tickets, newest first.
    func all(now: Date = Date()) -> [(ticket: String, content: Content, stored: Date)] {
        state.withLock { $0 }.filter { $0.value.expires > now }
            .map { ($0.key, $0.value.content, $0.value.expires.addingTimeInterval(-lifetime)) }
            .sorted { $0.2 > $1.2 }
    }

    /// Returns the content and ends the ticket, so that two calls cannot work on the same messages.
    func take(_ ticket: String, now: Date = Date()) -> Content? {
        state.withLock { $0.removeValue(forKey: ticket) }.flatMap { $0.expires > now ? $0.content : nil }
    }
}

/// The exact messages of a selection. Mail that arrives later is never included.
struct MailSelection: Sendable {
    var ids: [Envelope.Message.Identifier]
    /// The receipt of an unfinished move to Trash, which the rest of the move adds to.
    var receipt: String?
}

/// A message that iMCP moved to Trash, with what it takes to check on it.
struct TrashedMail: Sendable, Equatable {
    /// The identifier from before the move. Trash gives the message another one.
    let id: Envelope.Message.Identifier
    let accountID: String
    let messageID: String
    let subject: String?
}

enum MailBulkAction: Equatable, Sendable {
    case trash
    case archive
    case mark(isRead: Bool)

    var description: String {
        switch self {
        case .trash:
            return
                "Mail shows the changed messages in Trash. The mail server can take a few minutes to follow, and can undo it: check with mail_trash_status and the receipt."
        case .archive: return "Mail shows the changed messages in the archive."
        case .mark(let isRead): return isRead ? "Marked as read." : "Marked as unread."
        }
    }
}

/// A change to one message: where Mail finds it, and the mailbox that it moves to, if any.
struct MailBulkTask: Sendable {
    let target: MailScriptTarget
    var destination: MailDestination?
    var subject: String?
}

/// A mailbox that messages move to.
struct MailDestination: Hashable, Sendable {
    /// The mailbox's identifier in the index, such as `V10:23`.
    let id: String
    let accountID: String
    let mailbox: String
}

/// The messages in a mailbox, as the Mail app lists them.
struct MailboxListing: Sendable {
    private(set) var rows: [(rowID: Int64, messageID: String)] = []
    /// How many messages have each Message-ID. Copies of one message share it.
    private(set) var counts: [String: Int] = [:]

    /// - Parameter contents: Lines of a row and a Message-ID.
    init(_ contents: String) {
        for line in contents.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, let row = Int64(parts[0]) else { continue }
            rows.append((row, String(parts[1])))
            counts[String(parts[1]), default: 0] += 1
        }
    }

    /// Keeps the messages at `rows` from an earlier listing, and adds `others`.
    init(_ earlier: MailboxListing, rows: Set<Int64>, adding others: MailboxListing) {
        self.rows = earlier.rows.filter { rows.contains($0.rowID) } + others.rows
        for row in self.rows { counts[row.messageID, default: 0] += 1 }
    }

    /// Returns the messages that `earlier` does not have, by Message-ID, because a sync can change the rows.
    func arrivals(since earlier: MailboxListing) -> [(rowID: Int64, messageID: String)] {
        rows.filter { counts[$0.messageID, default: 0] > earlier.counts[$0.messageID, default: 0] }
    }
}

/// What happened to the messages of one call.
struct MailBulkOutcome: Sendable {
    var changed: [(id: Envelope.Message.Identifier, task: MailBulkTask)] = []
    var failures: [(id: Envelope.Message.Identifier, error: any Error)] = []
    /// Changes that Mail was asked for but has not confirmed. They may have happened, or may still happen.
    var uncertain: [(id: Envelope.Message.Identifier, task: MailBulkTask)] = []
    var pending: [Envelope.Message.Identifier]
    /// Messages that arrived where this call moved messages, but that it did not choose.
    var unexpected: [String] = []

    /// Notes a change that Mail got, so that it has a record even if the call ends early.
    mutating func send(_ id: Envelope.Message.Identifier, _ task: MailBulkTask) {
        uncertain.append((id, task))
        pending.removeAll { $0 == id }
    }

    mutating func confirm(_ ids: Set<Envelope.Message.Identifier>) {
        changed += uncertain.filter { ids.contains($0.id) }
        uncertain.removeAll { ids.contains($0.id) }
    }

    mutating func fail(_ id: Envelope.Message.Identifier, _ error: any Error) {
        failures.append((id, error))
        pending.removeAll { $0 == id }
    }
}

extension MailService {
    @ToolBuilder var bulkTools: [Tool] {
        Tool(
            name: "mail_messages_select",
            description:
                "Select all messages that match filters, to trash, archive or mark them together. Changes nothing. Returns the count, counts by sender, a sample, and a selection that holds exactly these messages, for mail_messages_trash, mail_messages_archive or mail_messages_mark. A selection holds up to \(maximumSelectedMessages) messages; for more, select again with nextCursor. Leaves out Trash. Filters work as in mail_messages_search. Show the user the result and get their approval before you use the selection.",
            inputSchema: .object(
                properties: mailFilterProperties.merging(
                    [
                        "cursor": .string(
                            description:
                                "The nextCursor value from a selection that was full, with the same filters, to select the older messages"
                        )
                    ]
                ) { $1 },
                additionalProperties: false
            ),
            annotations: .init(title: "Select Mail", readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            try await self.select(arguments)
        }

        Tool(
            name: "mail_messages_mark",
            description:
                "Mark emails as read or unread in the Mail app. \(targetGuidance) The local index can take a moment to show the change.",
            inputSchema: .object(
                properties: mailTargetProperties.merging(
                    ["isRead": .boolean(description: "true to mark as read, false to mark as unread")]
                ) { $1 },
                required: ["isRead"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mark Mail Read or Unread",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: true
            )
        ) { arguments in
            guard let isRead = arguments["isRead"]?.boolValue else {
                throw MailError.invalidArgument("isRead must be true or false")
            }
            return try await self.change(arguments, .mark(isRead: isRead))
        }

        Tool(
            name: "mail_messages_trash",
            description:
                "Move emails to Trash in the Mail app. \(targetGuidance) Never deletes permanently: a message that is already in Trash is an error. Checks each message just before its move, and checks Trash once after all the moves of the call. Counts a message as changed only when Mail shows it in Trash. Unconfirmed messages are not failures and need no retry: check them later with the receipt. If the result lists unexpected messages, stop and tell the user: they can move them back in Mail. Returns a receipt to check later with mail_trash_status.",
            inputSchema: .object(properties: mailTargetProperties, additionalProperties: false),
            annotations: .init(
                title: "Move Mail to Trash",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: true
            )
        ) { arguments in
            try await self.change(arguments, .trash)
        }

        Tool(
            name: "mail_messages_archive",
            description:
                "Move emails out of the inbox to their account's archive in the Mail app. Not available for Gmail accounts, where Mail has no reliable way to do it. \(targetGuidance) A message's @id can change, so search again to find it.",
            inputSchema: .object(properties: mailTargetProperties, additionalProperties: false),
            annotations: .init(
                title: "Archive Mail",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: true
            )
        ) { arguments in
            try await self.change(arguments, .archive)
        }

        Tool(
            name: "mail_trash_status",
            description:
                "Check whether the messages of an earlier mail_messages_trash call are in Trash now, according to the Mail app. A server can undo a move at the next sync, so check again after a few minutes to be sure. Messages that the user moved back also count as not in Trash.",
            inputSchema: .object(
                properties: [
                    "receipt": .string(
                        description:
                            "The receipt from mail_messages_trash. Omit to list the recent receipts, for example after a canceled call."
                    )
                ],
                additionalProperties: false
            ),
            annotations: .init(title: "Check Mail in Trash", readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            try await self.trashStatus(arguments)
        }
    }

    // MARK: - Selecting

    /// Finds the messages that match filters, and keeps their identifiers for another call.
    private func select(_ arguments: [String: Value]) async throws -> Value {
        var request = try searchRequest(arguments)
        guard
            request.sender != nil || !request.otherSenders.isEmpty || request.subject != nil
                || !request.otherSubjects.isEmpty || request.recipient != nil || request.mailboxID != nil
                || request.startDate != nil || request.endDate != nil
        else {
            throw MailError.invalidArgument(
                "set at least one of sender, senders, subject, subjects, recipient, mailbox, start or end"
            )
        }
        request.limit = maximumBulkMessages
        let mailboxes = try await withStore { store in try await store.mailboxes() }
        request.homeMailboxIDs = Set(
            mailboxes.filter { MailScriptTarget.location(of: $0.url) != nil && !Self.isTrash($0.url) }
                .map(\.id)
        )

        // One search returns at most `maximumBulkMessages`, so a large selection takes several.
        var records: [Envelope.Message] = []
        repeat {
            let page = request
            let result = try await retryingSearch { store in try await store.search(page) }
            records += result.records
            request.cursor = result.nextCursor
        } while request.cursor != nil && records.count < maximumSelectedMessages
        let selection =
            records.isEmpty ? nil : selections.store(MailSelection(ids: records.map(\.id), receipt: nil))
        return Self.selectionValue(records, nextCursor: request.cursor, selection: selection)
    }

    /// Whether a mailbox URL names a Trash mailbox.
    static func isTrash(_ mailboxURL: String?) -> Bool {
        MailScriptTarget.location(of: mailboxURL).map { isTrash(path: $0.mailbox) } ?? false
    }

    static func isTrash(path: String) -> Bool {
        let name = path.split(separator: "/").last?.lowercased() ?? ""
        return ["trash", "bin", "deleted messages", "deleted items"].contains(name)
    }

    private static func selectionValue(
        _ records: [Envelope.Message],
        nextCursor: Envelope.Message.FetchRequest.Cursor?,
        selection: String?
    ) -> Value {
        func counts(_ key: (Envelope.Message) -> String) -> [(name: String, count: Int)] {
            Dictionary(grouping: records, by: key).map { ($0.key, $0.value.count) }
                .sorted { ($1.count, $0.name) < ($0.count, $1.name) }
        }
        let names = Dictionary(
            records.compactMap { record in record.senderName.map { (record.sender?.lowercased() ?? "", $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        let senders = counts { $0.sender?.lowercased() ?? "" }
        // Spread over the whole selection, so that an odd group is not hidden behind the newest mail.
        let step = max(1, (records.count + sampleSize - 1) / sampleSize)
        let sample = stride(from: 0, to: records.count, by: step).map { records[$0] }
        return [
            "matchCount": .int(records.count),
            "hasMore": .bool(nextCursor != nil),
            "nextCursor": nextCursor.map { .string($0.description) } ?? .null,
            "selection": selection.map(Value.string) ?? .null,
            "senders": .array(
                senders.prefix(maximumListedSenders).map {
                    senderValue(email: $0.name, name: names[$0.name], count: $0.count)
                }
            ),
            "otherSenderCount": .int(max(0, senders.count - maximumListedSenders)),
            "mailboxes": .array(
                counts { MailScriptTarget.location(of: $0.mailboxURL)?.mailbox ?? "" }
                    .map { ["name": .string($0.name), "count": .int($0.count)] }
            ),
            "newest": records.first.map { .string($0.date.formatted(.iso8601)) } ?? .null,
            "oldest": records.last.map { .string($0.date.formatted(.iso8601)) } ?? .null,
            "sample": .array(
                sample.map {
                    [
                        "dateReceived": .string($0.date.formatted(.iso8601)),
                        "sender": $0.sender.map(Value.string) ?? .null,
                        "subject": $0.subject.map(Value.string) ?? .null,
                    ]
                }
            ),
            "description": .string(
                "Nothing was changed."
                    + (nextCursor == nil
                        ? ""
                        : " More messages match than one selection can hold: select again with the same filters and nextCursor as cursor for the older ones.")
            ),
        ]
    }

    static func senderValue(email: String?, name: String?, count: Int) -> Value {
        [
            "email": email.flatMap { $0.isEmpty ? nil : .string($0) } ?? .null,
            "name": name.map(Value.string) ?? .null,
            "count": .int(count),
        ]
    }

    // MARK: - Changing

    /// Changes the messages that the arguments name, by `id`, `ids` or `selection`.
    private func change(_ arguments: [String: Value], _ action: MailBulkAction) async throws -> Value {
        let given = ["id", "ids", "selection"].filter { !(arguments[$0] ?? .null).isNull }
        guard given.count == 1, let value = arguments[given[0]] else {
            throw MailError.invalidArgument("pass exactly one of id, ids or selection")
        }

        var ticket: String?
        var selection: MailSelection
        switch given[0] {
        case "selection":
            guard let string = value.stringValue, let held = selections.take(string) else {
                throw MailError.invalidArgument(
                    "selection is not from mail_messages_select, has expired, is finished, or is in use by another call"
                )
            }
            (ticket, selection) = (string, held)
        case "ids":
            guard let values = value.arrayValue, !values.isEmpty, values.count <= maximumBulkMessages else {
                throw MailError.invalidArgument("ids must be a list of 1 to \(maximumBulkMessages) identifiers")
            }
            var seen: Set<Envelope.Message.Identifier> = []
            selection = MailSelection(ids: try values.map(Self.messageIdentifier).filter { seen.insert($0).inserted })
        default:
            selection = MailSelection(ids: [try Self.messageIdentifier(value)])
        }

        var outcome = MailBulkOutcome(pending: selection.ids)
        /// Keeps what is left for another call, and what moved for the receipt.
        func record() -> String? {
            // A move without a confirmation may have happened, so the receipt names it too.
            let tasks = outcome.changed + outcome.uncertain
            if action == .trash, !tasks.isEmpty {
                let moved = tasks.map { id, task in
                    TrashedMail(
                        id: id,
                        accountID: task.target.accountID,
                        messageID: task.target.messageID,
                        subject: task.subject
                    )
                }
                let receipt = selection.receipt ?? UUID().uuidString
                receipts.update(receipt) { ($0 ?? []) + moved }
                selection.receipt = receipt
            }
            guard !outcome.pending.isEmpty else { return nil }
            selection.ids = outcome.pending
            return selections.store(selection, as: ticket ?? UUID().uuidString)
        }
        do {
            try await run(action, &outcome)
        } catch {
            _ = record()
            throw error
        }
        let rest = record()
        let receipt: Value = selection.receipt.map(Value.string) ?? .null

        // The bulk form also has room for a receipt without a confirmation, and for unexpected messages.
        if given == ["id"], outcome.uncertain.isEmpty, outcome.unexpected.isEmpty {
            if let failure = outcome.failures.first { throw failure.error }
            guard outcome.pending.isEmpty else { throw MailActionError.timedOut }
            var result: [String: Value] = [
                "@context": "https://schema.org",
                "@type": "UpdateAction",
                "object": .string(selection.ids[0].description),
                "description": .string(action.description),
            ]
            if action == .trash { result["receipt"] = receipt }
            return .object(result)
        }
        var result = Self.bulkValue(outcome, action)
        result["selection"] = rest.map(Value.string) ?? .null
        if action == .trash { result["receipt"] = receipt }
        return .object(result)
    }

    /// Finds a message in Mail, and the mailbox that an action needs.
    private func task(for id: Envelope.Message.Identifier, _ action: MailBulkAction) async throws -> MailBulkTask {
        let (home, mailboxes, subject) = try await scriptTarget(for: id)
        switch action {
        case .mark:
            return MailBulkTask(target: home)
        case .trash:
            guard !Self.isTrash(path: home.mailbox) else { throw MailActionError.alreadyInTrash }
            guard let trash = Self.trashMailbox(in: mailboxes) else { throw MailActionError.noTrash }
            return MailBulkTask(target: home, destination: trash, subject: subject)
        case .archive:
            // Gmail keeps every message in All Mail, so Mail sees nothing to move.
            guard
                !mailboxes.contains(where: {
                    $0.mailbox.hasPrefix("[Gmail]/") || $0.mailbox.hasPrefix("[Google Mail]/")
                })
            else { throw MailActionError.gmailArchive }
            guard let archive = mailboxes.first(where: { $0.mailbox == "Archive" }) else {
                throw MailActionError.noArchive
            }
            guard home.mailbox.lowercased() == "inbox" else { throw MailActionError.notInInbox }
            return MailBulkTask(target: home, destination: archive, subject: subject)
        }
    }

    /// Returns the mailbox that Mail uses as an account's Trash. An account can have others, from other email apps.
    static func trashMailbox(in mailboxes: [MailDestination]) -> MailDestination? {
        for path in [
            "[Gmail]/Trash", "[Gmail]/Bin", "[Google Mail]/Trash", "[Google Mail]/Bin",
            "Deleted Messages", "Trash", "Deleted Items",
        ] {
            if let match = mailboxes.first(where: { $0.mailbox == path }) { return match }
        }
        return nil
    }

    /// Changes one message after another until nothing is left or the time is up, then confirms the moves together.
    ///
    /// Mail's `delete` and `move` find a message by its position, so they can change its neighbor when mail syncs.
    /// The script sets the mailbox of the message by its identifier instead, and checks its Message-ID just before.
    private func run(_ action: MailBulkAction, _ outcome: inout MailBulkOutcome) async throws {
        // Mail answers one request at a time, and one call's moves must not look like another's mistakes.
        guard
            bulkCallIsRunning.withLock({ running in
                defer { running = true }; return !running
            })
        else {
            throw MailActionError.busy
        }
        defer { bulkCallIsRunning.withLock { $0 = false } }
        let start = ContinuousClock.now
        var before: [MailDestination: MailboxListing] = [:]

        while let id = outcome.pending.first, ContinuousClock.now - start < timeBudget {
            try Task.checkCancellation()
            let task: MailBulkTask
            do {
                task = try await self.task(for: id, action)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                outcome.fail(id, error)
                continue
            }
            if let destination = task.destination {
                if before[destination] == nil {
                    do {
                        before[destination] = try await listing(of: destination)
                    } catch {
                        // Messages that already moved, to another account's mailbox, still need their confirmation.
                        if outcome.uncertain.isEmpty { throw error }
                        break
                    }
                }
                // The index can be behind the Mail app.
                if before[destination]?.rows.contains(where: { $0.rowID == task.target.rowID }) == true {
                    outcome.fail(id, action == .trash ? MailActionError.alreadyInTrash : .notInInbox)
                    continue
                }
            }

            do {
                try await perform(MailActionScript.change(action, task))
            } catch MailActionError.timedOut {
                // The change may still happen, and Mail is too busy for more.
                outcome.send(id, task)
                break
            } catch let error as MailActionError {
                outcome.fail(id, error)
                if error == .automationDenied { throw error }
                continue
            }
            outcome.send(id, task)
            if task.destination == nil { outcome.confirm([id]) }
        }
        if !before.isEmpty { await confirmMoves(&outcome, since: before) }
    }

    /// Looks at the mailboxes that messages moved to, to count only what arrived and to find anything else that did.
    ///
    /// What does not arrive in time, or when Mail is too busy to answer, stays uncertain.
    private func confirmMoves(
        _ outcome: inout MailBulkOutcome,
        since before: [MailDestination: MailboxListing]
    ) async {
        let sent = outcome.uncertain
        // A server can still be working on the messages of earlier calls, so those are not a surprise.
        let expected = Set(receipts.all().flatMap(\.content).map(\.messageID) + sent.map(\.task.target.messageID))
        for attempt in 1 ... confirmationAttempts {
            if attempt > 1 { try? await Task.sleep(for: .seconds(1)) }
            for (destination, earlier) in before {
                let now: MailboxListing
                do {
                    now = try await listing(of: destination)
                } catch MailActionError.timedOut {
                    return
                } catch {
                    continue
                }
                outcome.unexpected += now.arrivals(since: earlier).filter { !expected.contains($0.messageID) }
                    .map { "\(destination.id):\($0.rowID)" }
                // Copies of one message share a Message-ID, so each arrival confirms one copy.
                var arrived = now.counts
                for (messageID, count) in earlier.counts { arrived[messageID]? -= count }
                var confirmed: Set<Envelope.Message.Identifier> = []
                for (id, task) in sent where task.destination == destination {
                    guard let count = arrived[task.target.messageID], count > 0 else { continue }
                    arrived[task.target.messageID] = count - 1
                    confirmed.insert(id)
                }
                outcome.confirm(confirmed)
            }
            if outcome.uncertain.isEmpty || !outcome.unexpected.isEmpty { return }
        }
    }

    /// Lists a mailbox. Mail reads a file for each Message-ID, and never gives a row to another message,
    /// so after the first time this asks for the Message-IDs of new rows only.
    private func listing(of mailbox: MailDestination) async throws -> MailboxListing {
        let (accountID, path) = (mailbox.accountID, mailbox.mailbox)
        let listing: MailboxListing
        if let earlier = listings.withLock({ $0[mailbox] }) {
            let rows = Set(
                try await perform(MailActionScript.rows(accountID: accountID, mailbox: path))
                    .split(separator: "\n").compactMap { Int64($0) }
            )
            let new = rows.subtracting(earlier.rows.map(\.rowID)).sorted()
            let added =
                new.isEmpty
                ? ""
                : try await perform(MailActionScript.contents(accountID: accountID, mailbox: path, rows: new))
            listing = MailboxListing(earlier, rows: rows, adding: MailboxListing(added))
        } else {
            listing = MailboxListing(
                try await perform(MailActionScript.contents(accountID: accountID, mailbox: path))
            )
        }
        listings.withLock { $0[mailbox] = listing }
        return listing
    }

    /// Returns counts, with details of failures only, grouped by their reason.
    private static func bulkValue(_ outcome: MailBulkOutcome, _ action: MailBulkAction) -> [String: Value] {
        let failures = Dictionary(grouping: outcome.failures) { String(describing: $0.error) }
            .sorted { $0.value.count > $1.value.count }
        return [
            "@context": "https://schema.org",
            "@type": "UpdateAction",
            "changed": .int(outcome.changed.count),
            "pending": .int(outcome.pending.count),
            "unconfirmed": .int(outcome.uncertain.count),
            "unconfirmedIds": .array(
                outcome.uncertain.prefix(maximumListedFailures).map { .string($0.id.description) }
            ),
            "failed": .int(outcome.failures.count),
            "failures": .array(
                failures.map { reason, items in
                    [
                        "reason": .string(reason),
                        "count": .int(items.count),
                        "ids": .array(items.prefix(maximumListedFailures).map { .string($0.id.description) }),
                    ]
                }
            ),
            "unexpected": .array(outcome.unexpected.prefix(maximumListedFailures).map(Value.string)),
            "description": .string(
                (outcome.unexpected.isEmpty
                    ? ""
                    : "STOPPED: \(outcome.unexpected.count) messages that were not chosen arrived in the same mailbox during this call. The user may have moved them, or Mail may have made a mistake. Tell the user which they are, and do not continue without their approval. ")
                    + (outcome.pending.isEmpty
                        ? "" : "Not finished: call again to continue with the pending messages. ")
                    + (outcome.changed.isEmpty && outcome.uncertain.isEmpty ? "Nothing was changed. " : "")
                    + (outcome.changed.isEmpty ? "" : action.description + " ")
                    + (outcome.uncertain.isEmpty
                        ? ""
                        : "Mail has not confirmed \(outcome.uncertain.count) yet, which can be slow rather than wrong. Do not send them again: check "
                            + (action == .trash
                                ? "with mail_trash_status and the receipt." : "with mail_messages_search."))
            ),
        ]
    }

    // MARK: - Receipts

    /// Compares a receipt with what is in Trash now, or lists the recent receipts.
    private func trashStatus(_ arguments: [String: Value]) async throws -> Value {
        guard let receipt = try argument("receipt", in: arguments, as: \.stringValue) else {
            return [
                "receipts": .array(
                    receipts.all().prefix(maximumListedFailures).map {
                        [
                            "receipt": .string($0.ticket),
                            "count": .int($0.content.count),
                            "date": .string($0.stored.formatted(.iso8601)),
                        ]
                    }
                )
            ]
        }
        let moved = try trashed(receipt: receipt)
        let copies = try await locateInTrash(moved)
        let missing = moved.filter { copies[$0.id] == nil }
        return [
            "inTrash": .int(moved.count - missing.count),
            "notInTrash": .int(missing.count),
            "messagesNotInTrash": .array(
                missing.prefix(maximumListedFailures).map {
                    [
                        "previousId": .string($0.id.description),
                        "subject": $0.subject.map(Value.string) ?? .null,
                    ]
                }
            ),
        ]
    }

    private func trashed(receipt: String?) throws -> [TrashedMail] {
        guard let receipt, let moved = receipts.read(receipt) else {
            throw MailError.invalidArgument(
                "receipt is not from mail_messages_trash, or has expired. mail_trash_status without a receipt lists the recent ones."
            )
        }
        return moved
    }

    /// Finds messages in the Trash mailboxes of their accounts, by Message-ID.
    ///
    /// Two copies of one message have the same Message-ID, so each copy in Trash stands for one message only.
    /// An account can have more than one Trash mailbox, from other email apps.
    private func locateInTrash(
        _ moved: [TrashedMail]
    ) async throws -> [Envelope.Message.Identifier: (mailbox: String, rowID: Int64)] {
        let accountIDs = Set(moved.map(\.accountID))
        let mailboxes = try await withStore { store in try await store.mailboxes() }
        var copies: [String: [(mailbox: String, rowID: Int64)]] = [:]
        for mailbox in mailboxes where Self.isTrash(mailbox.url) {
            guard let location = MailScriptTarget.location(of: mailbox.url), accountIDs.contains(location.accountID)
            else { continue }
            let contents: String
            do {
                contents = try await perform(
                    MailActionScript.contents(accountID: location.accountID, mailbox: location.mailbox)
                )
            } catch MailActionError.scriptFailed {
                // The index can keep a mailbox that Mail no longer has.
                continue
            }
            for line in contents.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1)
                guard parts.count == 2, let row = Int64(parts[0]) else { continue }
                copies["\(location.accountID) \(parts[1])", default: []].append((location.mailbox, row))
            }
        }
        // The newest rows are the latest moves, so an older copy in Trash is used last.
        for key in copies.keys { copies[key]?.sort { $0.rowID < $1.rowID } }
        var found: [Envelope.Message.Identifier: (mailbox: String, rowID: Int64)] = [:]
        for message in moved where found[message.id] == nil {
            found[message.id] = copies["\(message.accountID) \(message.messageID)"]?.popLast()
        }
        return found
    }
}
