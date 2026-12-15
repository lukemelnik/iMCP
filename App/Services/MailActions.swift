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

    /// Each handler returns `done`, or the name of the reason that it changed nothing.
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

    private func perform(_ subroutine: NSAppleScript.Subroutine) async throws {
        switch try await scriptRunner.run(subroutine) {
        case "done": return
        case "notFound": throw MailActionError.notFound
        case "alreadyInTrash": throw MailActionError.alreadyInTrash
        case "noTrash": throw MailActionError.noTrash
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
