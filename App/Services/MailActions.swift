import Envelope
import Foundation
import MCP

/// Runs the script that changes messages in the Mail app.
///
/// Tests use a stand-in that sends nothing.
protocol MailScriptRunning: Sendable {
    /// Runs `subroutine` of ``MailActionScript/source`` and returns the outcome that it names.
    func run(_ subroutine: NSAppleScript.Subroutine) async throws -> String
}

/// Runs the script in the Mail app, which asks the person to allow it the first time.
struct AppleMailScriptRunner: MailScriptRunning {
    func run(_ subroutine: NSAppleScript.Subroutine) async throws -> String {
        do {
            return try await NSAppleScript.execute(MailActionScript.source, calling: subroutine).stringValue ?? ""
        } catch let error as NSAppleScript.ExecutionError {
            switch error.number {
            case Int(errAEEventNotPermitted): throw MailActionError.automationDenied
            case Int(errAETimeout): throw MailActionError.timedOut
            default: throw MailActionError.scriptFailed(error.message)
            }
        }
    }
}

/// A message as the Mail app's scripting interface finds it.
struct MailScriptTarget: Equatable, Sendable {
    /// The account's identifier, which the index and the scripting interface share.
    let accountID: String
    /// The mailbox's path in the account, such as `[Gmail]/All Mail`.
    let mailbox: String
    /// The row in the index, which the scripting interface calls the message's `id`.
    let rowID: Int64
    /// The Message-ID in the message file, without angle brackets.
    /// The script changes a message only if this matches too.
    let messageID: String

    var parameters: [NSAppleScript.Subroutine.Parameter] {
        [.string(accountID), .string(mailbox), .string(String(rowID)), .string(messageID)]
    }

    /// Splits a mailbox URL, such as `imap://<account>/%5BGmail%5D/All%20Mail`, into its account and path.
    /// Returns `nil` for a mailbox that is not in an account, such as one that is only on this Mac.
    static func location(of mailboxURL: String?) -> (accountID: String, mailbox: String)? {
        guard let mailboxURL, let components = URLComponents(string: mailboxURL),
            let accountID = components.host, !accountID.isEmpty,
            let scheme = components.scheme, !["local", "file"].contains(scheme)
        else { return nil }
        let mailbox = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return mailbox.isEmpty ? nil : (accountID, mailbox)
    }
}

/// The script that changes messages.
///
/// Every value reaches a handler as a parameter, never as source text.
enum MailActionScript {
    static func mark(_ target: MailScriptTarget, isRead: Bool) -> NSAppleScript.Subroutine {
        .init("markMessage", target.parameters + [.boolean(isRead)])
    }

    static func trash(_ target: MailScriptTarget) -> NSAppleScript.Subroutine {
        .init("trashMessage", target.parameters)
    }

    static func archive(_ target: MailScriptTarget, to mailbox: String) -> NSAppleScript.Subroutine {
        .init("archiveMessage", target.parameters + [.string(mailbox)])
    }

    /// Reads the addresses that Mail can send from, and the text of the message.
    static func replyContext(_ target: MailScriptTarget) -> NSAppleScript.Subroutine {
        .init("replyContext", target.parameters)
    }

    static func reply(
        _ target: MailScriptTarget,
        text: String,
        from sender: String,
        toAll: Bool
    ) -> NSAppleScript.Subroutine {
        .init("replyMessage", target.parameters + [.string(text), .string(sender), .boolean(toAll)])
    }

    /// Each handler returns `done`, or the name of the reason that it changed nothing.
    /// The two reply handlers return more lines after `done`.
    static let source = """
        on findMessage(accountID, boxPath, rowText, messageID)
            tell application id "com.apple.mail"
                set theAccount to first account whose id is accountID
                set found to (messages of mailbox boxPath of theAccount whose id is (rowText as integer))
                if (count of found) is not 1 then return missing value
                set theMessage to item 1 of found
                if (message id of theMessage) is not messageID then return missing value
                return theMessage
            end tell
        end findMessage

        on markMessage(accountID, boxPath, rowText, messageID, isRead)
            with timeout of 120 seconds
                tell application id "com.apple.mail"
                    set theMessage to my findMessage(accountID, boxPath, rowText, messageID)
                    if theMessage is missing value then return "notFound"
                    set read status of theMessage to isRead
                    return "done"
                end tell
            end timeout
        end markMessage

        on trashMessage(accountID, boxPath, rowText, messageID)
            with timeout of 120 seconds
                tell application id "com.apple.mail"
                    set theMessage to my findMessage(accountID, boxPath, rowText, messageID)
                    if theMessage is missing value then return "notFound"
                    if (count of (messages of trash mailbox whose id is (rowText as integer))) > 0 then return "alreadyInTrash"
                    if not (move deleted messages to trash of (first account whose id is accountID)) then return "noTrash"
                    delete theMessage
                    return "done"
                end tell
            end timeout
        end trashMessage

        on archiveMessage(accountID, boxPath, rowText, messageID, archivePath)
            with timeout of 120 seconds
                tell application id "com.apple.mail"
                    set theMessage to my findMessage(accountID, boxPath, rowText, messageID)
                    if theMessage is missing value then return "notFound"
                    move theMessage to mailbox archivePath of (first account whose id is accountID)
                    return "done"
                end tell
            end timeout
        end archiveMessage

        on joinItems(theItems)
            set oldDelimiters to AppleScript's text item delimiters
            set AppleScript's text item delimiters to ","
            set joined to theItems as text
            set AppleScript's text item delimiters to oldDelimiters
            return joined
        end joinItems

        on replyContext(accountID, boxPath, rowText, messageID)
            with timeout of 120 seconds
                tell application id "com.apple.mail"
                    set theMessage to my findMessage(accountID, boxPath, rowText, messageID)
                    if theMessage is missing value then return "notFound"
                    set owned to {}
                    repeat with theAccount in (accounts whose enabled is true)
                        set theAddresses to email addresses of theAccount
                        if class of theAddresses is list then set owned to owned & theAddresses
                    end repeat
                    return "done" & linefeed & my joinItems(owned) & linefeed & (content of theMessage)
                end tell
            end timeout
        end replyContext

        on replyMessage(accountID, boxPath, rowText, messageID, replyText, senderAddress, toAll)
            with timeout of 120 seconds
                tell application id "com.apple.mail"
                    set theMessage to my findMessage(accountID, boxPath, rowText, messageID)
                    if theMessage is missing value then return "notFound"
                    set senderText to senderAddress
                    repeat with theAccount in (accounts whose enabled is true)
                        set theAddresses to email addresses of theAccount
                        if class of theAddresses is list and theAddresses contains senderAddress then
                            set theName to full name of theAccount
                            if theName is not missing value and theName is not "" then set senderText to theName & " <" & senderAddress & ">"
                            exit repeat
                        end if
                    end repeat
                    set theReply to reply theMessage opening window no reply to all toAll
                    try
                        set content of theReply to replyText
                        set sender of theReply to senderText
                        if (sender of theReply) does not contain senderAddress then
                            close theReply saving no
                            return "wrongSender"
                        end if
                        set recipientList to my joinItems(address of every recipient of theReply)
                        save theReply
                        delay 2
                        close theReply saving yes
                    on error errorText number errorNumber
                        try
                            close theReply saving no
                        end try
                        error errorText number errorNumber
                    end try
                    return "done" & linefeed & recipientList
                end tell
            end timeout
        end replyMessage
        """
}

enum MailActionError: LocalizedError, CustomStringConvertible, Equatable {
    case automationDenied
    case timedOut
    case scriptFailed(String)
    case unsupportedMailbox
    case unverifiable
    case notFound
    case notInInbox
    case noArchive
    case alreadyInTrash
    case noTrash
    case senderNotOwned(String, owned: [String])
    case senderUnclear(owned: [String])
    case wrongSender
    case replyTimedOut

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch self {
        case .automationDenied:
            return
                "Not authorized to send Apple events to Mail. Enable Mail for iMCP in System Settings > Privacy & Security > Automation."
        case .timedOut:
            return
                "Mail did not answer in time, so the outcome is unknown: the change may still happen. Check the message with mail_messages_search before you try again."
        case .scriptFailed(let message):
            return "Mail could not complete the request: \(message)"
        case .unsupportedMailbox:
            return "Nothing was changed: the message is not in an account's mailbox."
        case .unverifiable:
            return "Nothing was changed: the message has no Message-ID to confirm that it is the right one."
        case .notFound:
            return
                "Nothing was changed: Mail no longer has that message in that mailbox. Search again for its current @id."
        case .notInInbox:
            return "Nothing was changed: the message is not in the account's inbox, so it may already be archived."
        case .noArchive:
            return "Nothing was changed: the account has no archive mailbox."
        case .alreadyInTrash:
            return "Nothing was changed: the message is already in Trash, and iMCP never deletes permanently."
        case .noTrash:
            return
                "Nothing was changed: this account does not move deleted messages to Trash, so deleting could be permanent."
        case .senderNotOwned(let sender, let owned):
            return
                "No draft was saved: Mail has no account that sends from \(sender). It can send from: \(owned.joined(separator: ", "))."
        case .senderUnclear(let owned):
            return
                "No draft was saved: the message does not show which address to reply from. Ask the user, then pass it as from. Mail can send from: \(owned.joined(separator: ", "))."
        case .wrongSender:
            return "No draft was saved: Mail did not accept the sender address."
        case .replyTimedOut:
            return
                "Mail did not answer in time, so the outcome is unknown: the draft may still be saved. Ask the user to check Drafts in Mail before you try again."
        }
    }
}

/// The tools that change messages in the Mail app.
///
/// The index is read-only to iMCP, so changes go through Mail's scripting interface,
/// and Mail syncs them to the server.
/// The tools run only while "Allow tools that make changes" is on for Mail, which `Service.call` checks.
extension MailService {
    var writesEnabledByDefault: Bool { false }

    @ToolBuilder var actionTools: [Tool] {
        Tool(
            name: "mail_messages_mark",
            description:
                "Mark an email as read or unread in the Mail app. The local index can take a moment to show the change.",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "Message identifier from mail_messages_search"),
                    "isRead": .boolean(description: "true to mark as read, false to mark as unread"),
                ],
                required: ["id", "isRead"],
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
            let id = try Self.messageIdentifier(in: arguments)
            let target = try await self.scriptTarget(for: id).home
            try await self.perform(MailActionScript.mark(target, isRead: isRead))
            return Self.actionValue(id, isRead ? "Marked as read." : "Marked as unread.")
        }

        Tool(
            name: "mail_messages_trash",
            description:
                "Move an email to Trash in the Mail app. Never deletes permanently: a message that is already in Trash is an error. The mail server can take a few minutes to confirm the move, most of all right after archiving the same message. The message's @id can change, so search again to find it.",
            inputSchema: .object(
                properties: ["id": .string(description: "Message identifier from mail_messages_search")],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Move Mail to Trash",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: true
            )
        ) { arguments in
            let id = try Self.messageIdentifier(in: arguments)
            let target = try await self.scriptTarget(for: id).home
            try await self.perform(MailActionScript.trash(target))
            return Self.actionValue(
                id,
                "Mail accepted the move to Trash. The mail server can take a few minutes to confirm it, and can undo it; search again before reporting it as done."
            )
        }

        Tool(
            name: "mail_messages_archive",
            description:
                "Move an email out of the inbox to its account's archive in the Mail app (All Mail for Gmail). The message's @id can change, so search again to find it.",
            inputSchema: .object(
                properties: ["id": .string(description: "Message identifier from mail_messages_search")],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Archive Mail",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: true
            )
        ) { arguments in
            let id = try Self.messageIdentifier(in: arguments)
            let (home, mailboxes) = try await self.scriptTarget(for: id)
            guard let archive = Self.archiveMailbox(in: mailboxes) else { throw MailActionError.noArchive }
            guard let inbox = mailboxes.first(where: { $0.lowercased() == "inbox" }) else {
                throw MailActionError.notInInbox
            }
            // Gmail keeps every message in All Mail and only labels it INBOX,
            // so the copy to move is the inbox's, whatever the home mailbox is.
            let target = MailScriptTarget(
                accountID: home.accountID,
                mailbox: inbox,
                rowID: home.rowID,
                messageID: home.messageID
            )
            do {
                try await self.perform(MailActionScript.archive(target, to: archive))
            } catch MailActionError.notFound {
                throw MailActionError.notInInbox
            }
            return Self.actionValue(id, "Moved from the inbox to \(archive).")
        }

        Tool(
            name: "mail_reply_draft",
            description:
                "Save a reply to an email as a draft in the Mail app, in the same thread, with the original quoted below. Never sends: the user reviews the draft and sends it. Each call saves another draft. Tell the user the sender and recipients from the result.",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "Message identifier from mail_messages_search"),
                    "body": .string(
                        description: "Plain-text reply, with any sign-off. Do not include the original message."
                    ),
                    "from": .string(
                        description:
                            "Address to reply from, when the user names one. If omitted, uses the user's address that the email was sent to, or fails if that is unclear."
                    ),
                    "replyAll": .boolean(
                        description: "true to reply to all recipients, false to reply only to the sender",
                        default: false
                    ),
                ],
                required: ["id", "body"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Save Reply Draft",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: true
            )
        ) { arguments in
            let id = try Self.messageIdentifier(in: arguments)
            guard let body = arguments["body"]?.stringValue,
                !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw MailError.invalidArgument("body must be the text of the reply") }
            let from = arguments["from"].flatMap { $0.isNull ? nil : $0 }
            if let from, from.stringValue == nil { throw MailError.invalidArgument("from must be an address") }
            let replyAll = arguments["replyAll"].flatMap { $0.isNull ? nil : $0 }
            if let replyAll, replyAll.boolValue == nil {
                throw MailError.invalidArgument("replyAll must be true or false")
            }

            let target = try await self.scriptTarget(for: id).home
            let (record, content) = try await self.withStore { store in
                (try await store.record(for: id), try await store.content(for: id))
            }
            let context = try await self.perform(MailActionScript.replyContext(target))
                .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let owned = (context.first ?? "").split(separator: ",").map(String.init)
            let sender = try MailReply.sender(
                requested: from?.stringValue,
                owned: owned,
                headers: content.headers.map { ($0.name, $0.value) }
            )
            let text = MailReply.text(
                body: body,
                original: context.count > 1 ? String(context[1]) : "",
                author: content.headers.first { $0.name.lowercased() == "from" }?.value ?? record.sender,
                date: record.date
            )
            let recipients: String
            do {
                recipients = try await self.perform(
                    MailActionScript.reply(target, text: text, from: sender, toAll: replyAll?.boolValue ?? false)
                )
            } catch MailActionError.timedOut {
                throw MailActionError.replyTimedOut
            }
            let result: Value = [
                "@context": "https://schema.org",
                "@type": "ReplyAction",
                "object": .string(id.description),
                "sender": .string(sender),
                "recipient": .array(recipients.split(separator: ",").map { .string(String($0)) }),
                "description": "Saved in Drafts in Mail. Not sent.",
            ]
            return result
        }
    }

    /// Returns the path of an account's archive mailbox, given the paths of all its mailboxes.
    static func archiveMailbox(in mailboxes: [String]) -> String? {
        // Gmail first: a Gmail account can also have a label that is named Archive.
        ["[Gmail]/All Mail", "[Google Mail]/All Mail", "Archive"].first(where: mailboxes.contains)
    }

    private static func messageIdentifier(in arguments: [String: Value]) throws -> Envelope.Message.Identifier {
        guard let id = arguments["id"]?.stringValue.flatMap(Envelope.Message.Identifier.init) else {
            throw MailError.invalidArgument("id must be an identifier from mail_messages_search")
        }
        return id
    }

    /// Returns the message in its home mailbox, and the paths of all the mailboxes of its account.
    private func scriptTarget(
        for id: Envelope.Message.Identifier
    ) async throws -> (home: MailScriptTarget, mailboxes: [String]) {
        let (record, content, mailboxes) = try await withStore { store in
            (try await store.record(for: id), try await store.content(for: id), try await store.mailboxes())
        }
        guard let location = MailScriptTarget.location(of: record.mailboxURL) else {
            throw MailActionError.unsupportedMailbox
        }
        guard let messageID = content.messageID, !messageID.isEmpty else { throw MailActionError.unverifiable }
        let paths = mailboxes.compactMap { MailScriptTarget.location(of: $0.url) }
            .filter { $0.accountID == location.accountID }
            .map(\.mailbox)
        let home = MailScriptTarget(
            accountID: location.accountID,
            mailbox: location.mailbox,
            rowID: id.rowID,
            messageID: messageID
        )
        return (home, paths)
    }

    /// Runs a handler and returns what follows the line `done` in its answer.
    @discardableResult
    private func perform(_ subroutine: NSAppleScript.Subroutine) async throws -> String {
        let answer = try await scriptRunner.run(subroutine)
        if answer.hasPrefix("done\n") { return String(answer.dropFirst(5)) }
        switch answer {
        case "done": return ""
        case "notFound": throw MailActionError.notFound
        case "alreadyInTrash": throw MailActionError.alreadyInTrash
        case "noTrash": throw MailActionError.noTrash
        case "wrongSender": throw MailActionError.wrongSender
        default: throw MailActionError.scriptFailed("Mail returned an unexpected answer")
        }
    }

    private static func actionValue(_ id: Envelope.Message.Identifier, _ description: String) -> Value {
        [
            "@context": "https://schema.org",
            "@type": "UpdateAction",
            "object": .string(id.description),
            "description": .string(description),
        ]
    }
}

/// The parts of a reply that do not depend on the Mail app.
enum MailReply {
    /// Returns the address to reply from: the requested one, or the one that the message was sent to.
    static func sender(
        requested: String?,
        owned: [String],
        headers: [(name: String, value: String)]
    ) throws -> String {
        if let requested {
            let requested = requested.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let match = owned.first(where: { $0.lowercased() == requested.lowercased() }) else {
                throw MailActionError.senderNotOwned(requested, owned: owned)
            }
            return match
        }
        // The visible recipients decide. A message that hides them, such as a Bcc, can still name its delivery address.
        for names in [["to", "cc"], ["delivered-to", "x-original-to"]] {
            let addressed = Set(
                headers.filter { names.contains($0.name.lowercased()) }.flatMap { addresses(in: $0.value) }
            )
            let matches = owned.filter { addressed.contains($0.lowercased()) }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 { break }
        }
        throw MailActionError.senderUnclear(owned: owned)
    }

    /// Returns the reply with the original quoted below it.
    static func text(body: String, original: String, author: String?, date: Date) -> String {
        let reply = lines(body.trimmingCharacters(in: .newlines)).joined(separator: "\n")
        // Mail's text has an object replacement character in place of each image.
        let original = original.replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else { return reply }
        let day = date.formatted(date: .abbreviated, time: .shortened)
        let quote = lines(original).map { $0.hasPrefix(">") ? ">\($0)" : "> \($0)" }.joined(separator: "\n")
        return "\(reply)\n\nOn \(day), \(author ?? "the sender") wrote:\n\(quote)"
    }

    private static func lines(_ text: String) -> [String] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    }

    private static func addresses(in header: String) -> [String] {
        header.lowercased().split { "<>,;\"() \t\r\n".contains($0) }.filter { $0.contains("@") }.map(String.init)
    }
}
