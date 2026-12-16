import Carbon
import Envelope
import Foundation
import MCP

/// Runs the script that changes messages in the Mail app.
///
/// Tests use a stand-in that sends nothing.
protocol MailScriptRunning: Sendable {
    /// Runs `subroutine` of ``MailActionScript/source`` and returns the outcome that it names.
    func run(_ subroutine: NSAppleScript.Subroutine) async throws -> String

    /// Whether Mail is open and answers without asking the person first.
    var answersWithoutPrompt: Bool { get }
}

/// Runs the script in the Mail app, which asks the person to allow it the first time.
struct AppleMailScriptRunner: MailScriptRunning {
    var answersWithoutPrompt: Bool {
        let mail = NSAppleEventDescriptor(bundleIdentifier: "com.apple.mail")
        guard let target = mail.aeDesc else { return false }
        return AEDeterminePermissionToAutomateTarget(target, typeWildCard, typeWildCard, false) == noErr
    }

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
    /// Changes one message.
    static func change(_ action: MailBulkAction, _ task: MailBulkTask) -> NSAppleScript.Subroutine {
        if case .mark(let isRead) = action {
            return .init("markMessage", task.target.parameters + [.boolean(isRead)])
        }
        return .init("moveMessage", task.target.parameters + [.string(task.destination?.mailbox ?? "")])
    }

    /// Lists the row and Message-ID of each message in a mailbox.
    static func contents(accountID: String, mailbox: String) -> NSAppleScript.Subroutine {
        .init("mailboxContents", [.string(accountID), .string(mailbox)])
    }

    /// Lists the rows of a mailbox. Unlike a Message-ID, a row does not make Mail read the message's file.
    static func rows(accountID: String, mailbox: String) -> NSAppleScript.Subroutine {
        .init("mailboxRows", [.string(accountID), .string(mailbox)])
    }

    /// Lists the row and Message-ID of the messages at some rows, without those that are gone.
    static func contents(
        accountID: String,
        mailbox: String,
        rows: [Int64]
    ) -> NSAppleScript.Subroutine {
        .init("rowContents", [.string(accountID), .string(mailbox), .strings(rows.map(String.init))])
    }

    /// Lists the identifier, name and addresses of each account.
    static let accounts = NSAppleScript.Subroutine("accountList", [])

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

    /// Reads the addresses that Mail can send from.
    static let senderAddresses = NSAppleScript.Subroutine("senderAddresses", [])

    static func draft(_ draft: MailDraft, from sender: String) -> NSAppleScript.Subroutine {
        .init(
            "draftMessage",
            [
                .strings(draft.to), .strings(draft.cc), .strings(draft.bcc),
                .string(draft.subject), .string(draft.body), .string(sender),
            ]
        )
    }

    /// Each handler returns `done`, or the name of the reason that it changed nothing.
    /// The reply and draft handlers return more lines after `done`.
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

        -- Mail's `delete` and `move`, and any search with `whose`, find a message by its position in the list.
        -- When mail syncs in between, they change its neighbor. A reference by id has no position.
        -- It also finds messages in other mailboxes, so the Message-ID is what confirms the message.
        on moveMessage(accountID, boxPath, rowText, messageID, otherPath)
            with timeout of 30 seconds
                tell application id "com.apple.mail"
                    set theAccount to first account whose id is accountID
                    set theBox to mailbox otherPath of theAccount
                    set rowID to rowText as integer
                    try
                        set foundID to message id of («class mssg» id rowID of mailbox boxPath of theAccount)
                    on error number -1728
                        return "notFound"
                    end try
                    if foundID is not messageID then return "notFound"
                    set mailbox of («class mssg» id rowID of mailbox boxPath of theAccount) to theBox
                    return "done"
                end tell
            end timeout
        end moveMessage

        on markMessage(accountID, boxPath, rowText, messageID, isRead)
            with timeout of 30 seconds
                tell application id "com.apple.mail"
                    set theAccount to first account whose id is accountID
                    set rowID to rowText as integer
                    try
                        set foundID to message id of («class mssg» id rowID of mailbox boxPath of theAccount)
                    on error number -1728
                        return "notFound"
                    end try
                    if foundID is not messageID then return "notFound"
                    set read status of («class mssg» id rowID of mailbox boxPath of theAccount) to isRead
                    return "done"
                end tell
            end timeout
        end markMessage

        on mailboxContents(accountID, boxPath)
            with timeout of 120 seconds
                tell application id "com.apple.mail"
                    set {theRows, theIDs} to {id, message id} of messages of mailbox boxPath of (first account whose id is accountID)
                end tell
            end timeout
            set theLines to {"done"}
            repeat with i from 1 to count of theRows
                set end of theLines to ((item i of theRows) as text) & " " & ((item i of theIDs) as text)
            end repeat
            return my joinWith(theLines, linefeed)
        end mailboxContents

        on mailboxRows(accountID, boxPath)
            with timeout of 120 seconds
                tell application id "com.apple.mail"
                    set theRows to id of messages of mailbox boxPath of (first account whose id is accountID)
                end tell
            end timeout
            return my joinWith({"done"} & theRows, linefeed)
        end mailboxRows

        on rowContents(accountID, boxPath, rowTexts)
            set theLines to {"done"}
            with timeout of 30 seconds
                tell application id "com.apple.mail"
                    set theAccount to first account whose id is accountID
                    repeat with rowText in rowTexts
                        set rowID to (contents of rowText) as integer
                        try
                            set foundID to message id of («class mssg» id rowID of mailbox boxPath of theAccount)
                            set end of theLines to (rowID as text) & " " & foundID
                        on error number -1728
                        end try
                    end repeat
                end tell
            end timeout
            return my joinWith(theLines, linefeed)
        end rowContents

        on accountList()
            set theLines to {"done"}
            with timeout of 10 seconds
                tell application id "com.apple.mail"
                    repeat with theAccount in accounts
                        set theAddresses to email addresses of theAccount
                        if class of theAddresses is not list then set theAddresses to {}
                        set end of theLines to (id of theAccount) & tab & (name of theAccount) & tab & my joinItems(theAddresses)
                    end repeat
                end tell
            end timeout
            return my joinWith(theLines, linefeed)
        end accountList

        on joinItems(theItems)
            return my joinWith(theItems, ",")
        end joinItems

        on joinWith(theItems, theDelimiter)
            set oldDelimiters to AppleScript's text item delimiters
            set AppleScript's text item delimiters to theDelimiter
            set joined to theItems as text
            set AppleScript's text item delimiters to oldDelimiters
            return joined
        end joinWith

        on ownedAddresses()
            tell application id "com.apple.mail"
                set owned to {}
                repeat with theAccount in (accounts whose enabled is true)
                    set theAddresses to email addresses of theAccount
                    if class of theAddresses is list then set owned to owned & theAddresses
                end repeat
                return my joinItems(owned)
            end tell
        end ownedAddresses

        on senderAddresses()
            with timeout of 120 seconds
                return "done" & linefeed & my ownedAddresses()
            end timeout
        end senderAddresses

        on discardDraft(theDraft)
            tell application id "com.apple.mail"
                try
                    close theDraft saving no
                end try
            end tell
        end discardDraft

        on saveDraft(theDraft, senderAddress)
            tell application id "com.apple.mail"
                set senderText to senderAddress
                repeat with theAccount in (accounts whose enabled is true)
                    set theAddresses to email addresses of theAccount
                    if class of theAddresses is list and theAddresses contains senderAddress then
                        set theName to full name of theAccount
                        if theName is not missing value and theName is not "" then set senderText to theName & " <" & senderAddress & ">"
                        exit repeat
                    end if
                end repeat
                set sender of theDraft to senderText
                if (sender of theDraft) does not contain senderAddress then
                    my discardDraft(theDraft)
                    return "wrongSender"
                end if
                set recipientList to my joinItems(address of every recipient of theDraft)
                save theDraft
                delay 2
                close theDraft saving yes
                return "done" & linefeed & recipientList
            end tell
        end saveDraft

        on draftMessage(toList, ccList, bccList, subjectText, bodyText, senderAddress)
            with timeout of 120 seconds
                tell application id "com.apple.mail"
                    set theDraft to make new outgoing message with properties {visible:false, subject:subjectText, content:bodyText}
                    try
                        repeat with theAddress in toList
                            make new to recipient at end of to recipients of theDraft with properties {address:(theAddress as text)}
                        end repeat
                        repeat with theAddress in ccList
                            make new cc recipient at end of cc recipients of theDraft with properties {address:(theAddress as text)}
                        end repeat
                        repeat with theAddress in bccList
                            make new bcc recipient at end of bcc recipients of theDraft with properties {address:(theAddress as text)}
                        end repeat
                        return my saveDraft(theDraft, senderAddress)
                    on error errorText number errorNumber
                        my discardDraft(theDraft)
                        error errorText number errorNumber
                    end try
                end tell
            end timeout
        end draftMessage

        on replyContext(accountID, boxPath, rowText, messageID)
            with timeout of 120 seconds
                tell application id "com.apple.mail"
                    set theMessage to my findMessage(accountID, boxPath, rowText, messageID)
                    if theMessage is missing value then return "notFound"
                    return "done" & linefeed & my ownedAddresses() & linefeed & (content of theMessage)
                end tell
            end timeout
        end replyContext

        on replyMessage(accountID, boxPath, rowText, messageID, replyText, senderAddress, toAll)
            with timeout of 120 seconds
                tell application id "com.apple.mail"
                    set theMessage to my findMessage(accountID, boxPath, rowText, messageID)
                    if theMessage is missing value then return "notFound"
                    set theReply to reply theMessage opening window no reply to all toAll
                    try
                        set content of theReply to replyText
                        return my saveDraft(theReply, senderAddress)
                    on error errorText number errorNumber
                        my discardDraft(theReply)
                        error errorText number errorNumber
                    end try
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
    case unconfirmed
    case gmailArchive
    case noTrash
    case senderNotOwned(String, owned: [String])
    case senderUnclear(owned: [String])
    case wrongSender
    case draftTimedOut
    case busy

    /// Creates the error for an outcome that the script names.
    init(outcome: String) {
        switch outcome {
        case "notFound": self = .notFound
        case "wrongSender": self = .wrongSender
        default: self = .scriptFailed("Mail returned an unexpected answer")
        }
    }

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
        case .unconfirmed:
            return
                "Mail accepted the move but did not show the message in its new mailbox, so the outcome is unknown: it may still happen. Check with mail_trash_status or mail_messages_search before you try again."
        case .gmailArchive:
            return
                "Nothing was changed: Mail has no reliable way to archive one Gmail message. Ask the user to archive it in Mail."
        case .noTrash:
            return "Nothing was changed: iMCP found no Trash mailbox for the account."
        case .senderNotOwned(let sender, let owned):
            return
                "No draft was saved: Mail has no account that sends from \(sender). It can send from: \(owned.joined(separator: ", "))."
        case .senderUnclear(let owned):
            return
                "No draft was saved: it is not clear which address to send from. Ask the user, then pass it as from. Mail can send from: \(owned.joined(separator: ", "))."
        case .wrongSender:
            return "No draft was saved: Mail did not accept the sender address."
        case .busy:
            return
                "Nothing was changed: another call is changing messages. Wait for its result, then try again. A selection is still valid."
        case .draftTimedOut:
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
            name: "mail_draft",
            description:
                "Save a new email as a draft in the Mail app, from the address that the user chooses. Never sends: the user reviews the draft and sends it. For a reply, use mail_reply_draft. A saved draft cannot be edited: to change one, save a new draft, then move the old one to Trash with mail_messages_trash. Tell the user the sender and recipients from the result.",
            inputSchema: .object(
                properties: [
                    "to": .string(description: "Comma-separated recipient addresses"),
                    "cc": .string(description: "Comma-separated CC addresses"),
                    "bcc": .string(description: "Comma-separated BCC addresses"),
                    "subject": .string(),
                    "body": .string(description: "Plain-text body, with any sign-off"),
                    "from": .string(
                        description:
                            "Address to send from. If the user did not name one, omit it: the error lists the addresses to choose from."
                    ),
                ],
                required: ["to", "subject", "body"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Save Mail Draft",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: true
            )
        ) { arguments in
            let draft = try MailDraft(arguments)
            let owned = try await self.perform(MailActionScript.senderAddresses)
                .split(separator: ",").map(String.init)
            let sender = try MailReply.sender(
                requested: try MailDraft.text("from", in: arguments),
                owned: owned,
                headers: []
            )
            return try await self.saveDraft(
                MailActionScript.draft(draft, from: sender),
                from: sender,
                type: "CreateAction"
            )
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
            let id = try Self.messageIdentifier(arguments["id"] ?? .null)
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
            return try await self.saveDraft(
                MailActionScript.reply(target, text: text, from: sender, toAll: replyAll?.boolValue ?? false),
                from: sender,
                type: "ReplyAction"
            )
        }
    }

    static func messageIdentifier(_ value: Value) throws -> Envelope.Message.Identifier {
        guard let id = value.stringValue.flatMap(Envelope.Message.Identifier.init) else {
            throw MailError.invalidArgument("a message identifier must be an @id from mail_messages_search")
        }
        return id
    }

    /// Returns the message in its home mailbox, and the paths of all the mailboxes of its account.
    func scriptTarget(
        for id: Envelope.Message.Identifier
    ) async throws -> (home: MailScriptTarget, mailboxes: [MailDestination], subject: String?) {
        let (record, content, mailboxes) = try await withStore { store in
            (try await store.record(for: id), try await store.content(for: id), try await store.mailboxes())
        }
        guard let location = MailScriptTarget.location(of: record.mailboxURL) else {
            throw MailActionError.unsupportedMailbox
        }
        guard let messageID = content.messageID, !messageID.isEmpty else { throw MailActionError.unverifiable }
        let paths = mailboxes.compactMap { mailbox in
            MailScriptTarget.location(of: mailbox.url).map {
                MailDestination(id: mailbox.id.description, accountID: $0.accountID, mailbox: $0.mailbox)
            }
        }.filter { $0.accountID == location.accountID }
        let home = MailScriptTarget(
            accountID: location.accountID,
            mailbox: location.mailbox,
            rowID: id.rowID,
            messageID: messageID
        )
        return (home, paths, record.subject)
    }

    /// Runs a handler and returns what follows the line `done` in its answer.
    @discardableResult
    func perform(_ subroutine: NSAppleScript.Subroutine) async throws -> String {
        let answer = try await scriptRunner.run(subroutine)
        if answer.hasPrefix("done\n") { return String(answer.dropFirst(5)) }
        if answer == "done" { return "" }
        throw MailActionError(outcome: answer)
    }

    /// Runs a handler that saves a draft, and returns its sender and recipients.
    private func saveDraft(
        _ subroutine: NSAppleScript.Subroutine,
        from sender: String,
        type: String
    ) async throws -> Value {
        let recipients: String
        do {
            recipients = try await perform(subroutine)
        } catch MailActionError.timedOut {
            throw MailActionError.draftTimedOut
        }
        return [
            "@context": "https://schema.org",
            "@type": .string(type),
            "sender": .string(sender),
            "recipient": .array(recipients.split(separator: ",").map { .string(String($0)) }),
            "description": "Saved in Drafts in Mail. Not sent.",
        ]
    }

}

/// A new message to save as a draft.
struct MailDraft: Equatable, Sendable {
    let to: [String]
    let cc: [String]
    let bcc: [String]
    let subject: String
    let body: String

    init(_ arguments: [String: Value]) throws {
        to = try Self.addresses("to", in: arguments)
        cc = try Self.addresses("cc", in: arguments)
        bcc = try Self.addresses("bcc", in: arguments)
        subject = try Self.text("subject", in: arguments) ?? ""
        body = try Self.text("body", in: arguments) ?? ""
        guard !to.isEmpty else { throw MailError.invalidArgument("to must have an address") }
        guard !subject.contains(where: \.isNewline) else {
            throw MailError.invalidArgument("subject must not contain line breaks")
        }
    }

    static func text(_ name: String, in arguments: [String: Value]) throws -> String? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let text = value.stringValue else { throw MailError.invalidArgument("\(name) must be text") }
        return text
    }

    private static func addresses(_ name: String, in arguments: [String: Value]) throws -> [String] {
        let addresses = (try text(name, in: arguments) ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for address in addresses {
            guard address.split(separator: "@", omittingEmptySubsequences: false).filter({ !$0.isEmpty }).count == 2,
                !address.contains(where: { $0.isWhitespace || "<>\"".contains($0) })
            else {
                throw MailError.invalidArgument("\(name) must have only addresses, such as name@example.com")
            }
        }
        return addresses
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
        if owned.count == 1 { return owned[0] }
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
