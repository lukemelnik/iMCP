import Foundation
import Envelope
import SQLite3
import os
import XCTest

final class MailTests: XCTestCase {
    func testPackageErrorsPreserveToolGuidance() throws {
        XCTAssertThrowsError(try MailService.shared.mailboxID(from: "INBOX")) { error in
            let description = String(describing: MailToolError(underlying: error))
            XCTAssertTrue(description.contains("@id"))
            XCTAssertTrue(description.contains("\"V10:12\""))
            XCTAssertTrue(description.contains("url field"))
        }
        XCTAssertEqual(try MailService.shared.mailboxID(from: "V10:12").description, "V10:12")
        XCTAssertThrowsError(try MailService.shared.mailboxID(from: "12"))
        XCTAssertEqual(
            String(
                describing: MailToolError(underlying: Envelope.Message.FetchRequest.ValidationError.limitOutOfRange)
            ),
            "Invalid argument: limit must be 1 through 100"
        )
        XCTAssertTrue(MailToolError(underlying: Envelope.MailError.databaseBusy).localizedDescription.contains("iMCP"))
    }

    func testSearchPageValueWithoutCount() {
        let value = Envelope.Store.SearchResult.pageValue(records: [], nextCursor: nil, indexedMessageCount: nil)
        let localIndex = value.objectValue?["localIndex"]?.objectValue
        XCTAssertEqual(localIndex?["indexedMessageCount"], .null)
        XCTAssertEqual(localIndex?["syncStatus"], "unknown")
        XCTAssertTrue(localIndex?["description"]?.stringValue?.contains("could not be counted") ?? false)
        XCTAssertEqual(value.objectValue?["itemListElement"], .array([]))
        XCTAssertEqual(value.objectValue?["nextCursor"], .null)
    }

    func testSearchPageValueWithCount() {
        let value = Envelope.Store.SearchResult.pageValue(records: [], nextCursor: nil, indexedMessageCount: 42)
        let localIndex = value.objectValue?["localIndex"]?.objectValue
        XCTAssertEqual(localIndex?["indexedMessageCount"], .int(42))
        XCTAssertTrue(localIndex?["description"]?.stringValue?.contains("before search filters") ?? false)
    }

    func testCompositionEncodingAndFailure() throws {
        let composition = MailComposition(
            to: "a@example.com,b@example.com",
            cc: "c@example.com",
            bcc: "d@example.com",
            subject: "A & B?#% café",
            body: "one\ntwo &+?#%"
        )
        let url = try composition.url
        XCTAssertTrue(url.absoluteString.hasPrefix("mailto:a%40example.com,b%40example.com?cc=c%40example.com&bcc="))
        XCTAssertTrue(url.absoluteString.contains("subject=A%20%26%20B%3F%23%25%20caf%C3%A9"))
        XCTAssertTrue(url.absoluteString.contains("body=one%0D%0Atwo%20%26%2B%3F%23%25"))
        XCTAssertThrowsError(try MailComposition(to: "a@example.com\r\nBcc: x@example.com").url)
        XCTAssertThrowsError(try MailComposition(subject: "Hi\nBcc: x").url)
        XCTAssertThrowsError(try composition.open(using: { _ in false })) { error in
            XCTAssertEqual(error as? MailError, .composeFailed)
            XCTAssertEqual(
                String(describing: error),
                "The default email app could not open the compose URL."
            )
        }
        var opened: URL?
        try composition.open {
            opened = $0; return true
        }
        XCTAssertEqual(opened, url)
        XCTAssertEqual(try MailComposition().url.absoluteString, "mailto:")
    }
}

/// Tests that run the Mail tools against a synthetic Mail folder.
final class MailIndexTests: XCTestCase {
    private var fixture: MailFixture!
    private var service: MailService!
    private var runner: RecordingMailScriptRunner!

    override func setUpWithError() throws {
        fixture = try MailFixture()
        runner = RecordingMailScriptRunner()
        service = MailService(mailDirectoryURL: fixture.root, scriptRunner: runner)
    }

    override func tearDown() {
        service = nil
        fixture = nil
    }

    private func writePlainMessage(rowID: Int64 = 1) throws {
        try fixture.writeMessage(
            rowID: rowID,
            mime: "Message-ID: <message-\(rowID)@example.com>\nContent-Type: text/plain\n\nHello"
        )
    }

    private func assertFails(
        _ tool: String,
        _ arguments: [String: Value],
        with expected: MailActionError,
        line: UInt = #line
    ) async {
        do {
            _ = try await call(tool, arguments)
            XCTFail("\(tool) must fail.", line: line)
        } catch {
            XCTAssertTrue(String(describing: error).contains(expected.localizedDescription), "\(error)", line: line)
        }
    }

    func testActionsNameTheMessageByRowAndMessageID() async throws {
        ServiceWrites.setEnabled(true, serviceID: service.serviceID)
        defer { ServiceWrites.setEnabled(false, serviceID: service.serviceID) }
        try writePlainMessage()
        _ = try await call("mail_messages_mark", ["id": "V10:1:1", "isRead": false])
        _ = try await call("mail_messages_trash", ["id": "V10:1:1"])
        _ = try await call("mail_messages_archive", ["id": "V10:1:1"])

        let target: [NSAppleScript.Subroutine.Parameter] = [
            .string(MailFixture.accountID), .string("INBOX"), .string("1"), .string("message-1@example.com"),
        ]
        XCTAssertEqual(
            runner.calls,
            [
                .init("markMessage", target + [.boolean(false)]),
                .init("trashMessage", target),
                .init("archiveMessage", target + [.string("Archive")]),
            ]
        )
    }

    func testActionsReportWhyNothingChanged() async throws {
        ServiceWrites.setEnabled(true, serviceID: service.serviceID)
        defer { ServiceWrites.setEnabled(false, serviceID: service.serviceID) }
        try writePlainMessage()
        runner.answer("notFound")
        await assertFails("mail_messages_mark", ["id": "V10:1:1", "isRead": true], with: .notFound)
        await assertFails("mail_messages_archive", ["id": "V10:1:1"], with: .notInInbox)
        runner.answer("alreadyInTrash")
        await assertFails("mail_messages_trash", ["id": "V10:1:1"], with: .alreadyInTrash)
        runner.answer("noTrash")
        await assertFails("mail_messages_trash", ["id": "V10:1:1"], with: .noTrash)
    }

    func testActionsSendNothingWithoutAConfirmedMessage() async throws {
        ServiceWrites.setEnabled(true, serviceID: service.serviceID)
        defer { ServiceWrites.setEnabled(false, serviceID: service.serviceID) }
        // The file at row 1 holds another message.
        try fixture.writeMessage(rowID: 1, mime: "Message-ID: <other@example.com>\nContent-Type: text/plain\n\nHello")
        for id in ["V10:1:1", "V10:1:99", "not an id"] {
            do {
                _ = try await call("mail_messages_trash", ["id": .string(id)])
                XCTFail("\(id) must fail.")
            } catch {}
        }
        XCTAssertEqual(runner.calls, [])
    }

    func testActionsAreOffUntilTurnedOn() async throws {
        ServiceWrites.setEnabled(false, serviceID: service.serviceID)
        try writePlainMessage()
        do {
            _ = try await call("mail_messages_trash", ["id": "V10:1:1"])
            XCTFail("The tool must be off.")
        } catch {}
        XCTAssertEqual(runner.calls, [])
    }

    func testReplyDraftUsesTheAddressTheMessageWasSentTo() async throws {
        ServiceWrites.setEnabled(true, serviceID: service.serviceID)
        defer { ServiceWrites.setEnabled(false, serviceID: service.serviceID) }
        try fixture.writeMessage(
            rowID: 1,
            mime:
                "Message-ID: <message-1@example.com>\nFrom: Bob <bob@example.com>\nTo: Me <Me@example.com>\nContent-Type: text/plain\n\nHello"
        )
        runner.answer("done\nme@example.com,work@example.com\n\u{FFFC}\nHello\rAre you free?")
        _ = try await call("mail_reply_draft", ["id": "V10:1:1", "body": "Yes."])
        _ = try await call(
            "mail_reply_draft",
            ["id": "V10:1:1", "body": "Yes.", "from": "Work@example.com", "replyAll": true]
        )
        await assertFails(
            "mail_reply_draft",
            ["id": "V10:1:1", "body": "Yes.", "from": "other@example.com"],
            with: .senderNotOwned("other@example.com", owned: ["me@example.com", "work@example.com"])
        )

        let names = runner.calls.map(\.name)
        XCTAssertEqual(names, ["replyContext", "replyMessage", "replyContext", "replyMessage", "replyContext"])
        let first = runner.calls[1].parameters
        XCTAssertEqual(Array(first.suffix(2)), [.string("me@example.com"), .boolean(false)])
        XCTAssertEqual(Array(runner.calls[3].parameters.suffix(2)), [.string("work@example.com"), .boolean(true)])
        guard case .string(let text) = first[4] else { return XCTFail("The fifth parameter must be the text.") }
        XCTAssertTrue(text.hasPrefix("Yes.\n\nOn "), text)
        XCTAssertTrue(text.hasSuffix("Bob <bob@example.com> wrote:\n> Hello\n> Are you free?"), text)
    }

    func testDraftUsesTheRequestedSender() async throws {
        ServiceWrites.setEnabled(true, serviceID: service.serviceID)
        defer { ServiceWrites.setEnabled(false, serviceID: service.serviceID) }
        runner.answer("done\nme@example.com,work@example.com")
        var arguments: [String: Value] = [
            "to": "a@example.com, b@example.com", "cc": "c@example.com", "subject": "Hi", "body": "One\nTwo",
        ]
        await assertFails(
            "mail_draft",
            arguments,
            with: .senderUnclear(owned: ["me@example.com", "work@example.com"])
        )
        arguments["from"] = "work@example.com"
        let result = try await call("mail_draft", arguments)
        XCTAssertEqual(result.objectValue?["sender"], "work@example.com")
        XCTAssertEqual(
            runner.calls.last,
            .init(
                "draftMessage",
                [
                    .strings(["a@example.com", "b@example.com"]), .strings(["c@example.com"]), .strings([]),
                    .string("Hi"), .string("One\nTwo"), .string("work@example.com"),
                ]
            )
        )

        let count = runner.calls.count
        for to in ["", "Alice", "a@example.com\nBcc: x@example.com"] {
            arguments["to"] = .string(to)
            do {
                _ = try await call("mail_draft", arguments)
                XCTFail("\(to) must fail.")
            } catch {}
        }
        XCTAssertEqual(runner.calls.count, count)
    }

    func testReplyDraftRefusesAnUnclearSender() throws {
        let owned = ["me@example.com", "work@example.com"]
        for value in ["team@example.com", "me@example.com, work@example.com"] {
            XCTAssertThrowsError(
                try MailReply.sender(requested: nil, owned: owned, headers: [("To", value)])
            ) { XCTAssertEqual($0 as? MailActionError, .senderUnclear(owned: owned)) }
        }
        // A longer address that contains an owned one is not a match.
        XCTAssertThrowsError(
            try MailReply.sender(requested: nil, owned: owned, headers: [("To", "not-me@example.com")])
        )
        XCTAssertEqual(
            try MailReply.sender(
                requested: nil,
                owned: owned,
                headers: [("To", "list@example.com"), ("Delivered-To", "work@example.com")]
            ),
            "work@example.com"
        )
    }

    func testMailboxLocations() {
        let gmail = MailScriptTarget.location(of: "imap://ACCOUNT/%5BGmail%5D/All%20Mail")
        XCTAssertEqual(gmail?.accountID, "ACCOUNT")
        XCTAssertEqual(gmail?.mailbox, "[Gmail]/All Mail")
        XCTAssertNil(MailScriptTarget.location(of: "local://ACCOUNT/Outbox"))
        XCTAssertNil(MailScriptTarget.location(of: nil))
        XCTAssertEqual(MailService.archiveMailbox(in: ["INBOX", "Archive", "[Gmail]/All Mail"]), "[Gmail]/All Mail")
        XCTAssertNil(MailService.archiveMailbox(in: ["INBOX"]))
    }

    func testActionScriptCompiles() throws {
        var errorInfo: NSDictionary?
        XCTAssertTrue(
            try XCTUnwrap(NSAppleScript(source: MailActionScript.source)).compileAndReturnError(&errorInfo),
            String(describing: errorInfo)
        )
    }

    func testMailboxesListReadsTheIndexAndAccountMap() async throws {
        let result = try await call("mail_mailboxes_list")
        let mailboxes = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(mailboxes.compactMap { $0.objectValue?["@id"]?.stringValue }, ["V10:2", "V10:1"])
        XCTAssertEqual(mailboxes.compactMap { $0.objectValue?["name"]?.stringValue }, ["Archive", "INBOX"])
        let account = try XCTUnwrap(mailboxes.first?.objectValue?["account"]?.objectValue)
        XCTAssertEqual(account["@id"], .string(MailFixture.accountID))
        XCTAssertEqual(account["email"], "alice@example.com")
    }

    func testSearchReturnsNewestFirstWithUnixEpochDates() async throws {
        let result = try await call("mail_messages_search")
        XCTAssertEqual(rowIDs(result), [3, 2, 1, 4])
        XCTAssertEqual(result.objectValue?["nextCursor"], .null)
        XCTAssertEqual(result.objectValue?["localIndex"]?.objectValue?["indexedMessageCount"], 4)

        let newest = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(newest["@id"], "V10:1:3")
        XCTAssertEqual(newest["mailbox"], "V10:1")
        XCTAssertEqual(newest["subject"], "Budget follow-up")
        XCTAssertEqual(newest["sender"]?.objectValue?["email"], "alice@example.com")
        // The index stores seconds since 1970, so another epoch would shift this date by years.
        XCTAssertEqual(newest["dateReceived"], "2026-01-16T09:00:00Z")
        XCTAssertEqual(newest["isRead"], false)
    }

    func testSearchFiltersCombine() async throws {
        let alice = try await call("mail_messages_search", ["sender": "ALICE", "subject": "budget"])
        XCTAssertEqual(rowIDs(alice), [3, 1])

        let unread = try await call("mail_messages_search", ["isRead": false])
        XCTAssertEqual(rowIDs(unread), [3, 1])

        let archive = try await call("mail_messages_search", ["mailbox": "V10:2"])
        XCTAssertEqual(rowIDs(archive), [4])
        XCTAssertEqual(archive.objectValue?["localIndex"]?.objectValue?["indexedMessageCount"], 1)

        do {
            _ = try await call("mail_messages_search", ["mailbox": "V10:99"])
            XCTFail("A mailbox that is not in the index must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("mailbox does not exist in the local index"))
        }
    }

    func testSearchMatchesAnyRecipient() async throws {
        let dave = try await call("mail_messages_search", ["recipient": "DAVE@"])
        XCTAssertEqual(rowIDs(dave), [3, 1])

        let erin = try await call("mail_messages_search", ["recipient": "erin", "sender": "alice"])
        XCTAssertEqual(rowIDs(erin), [1])

        let nobody = try await call("mail_messages_search", ["recipient": "zoe@example.com"])
        XCTAssertEqual(rowIDs(nobody), [])
    }

    func testSearchDateRangeIncludesStartAndExcludesEnd() async throws {
        let day = try await call(
            "mail_messages_search",
            ["start": "2026-01-15T00:00:00Z", "end": "2026-01-16T00:00:00Z"]
        )
        XCTAssertEqual(rowIDs(day), [2, 1])

        let bounds = try await call(
            "mail_messages_search",
            ["start": "2026-01-15T09:00:00Z", "end": "2026-01-15T12:00:00Z"]
        )
        XCTAssertEqual(rowIDs(bounds), [1])

        let offset = try await call(
            "mail_messages_search",
            ["start": "2026-01-15T10:00:00+01:00", "end": "2026-01-15T13:00:00+01:00"]
        )
        XCTAssertEqual(rowIDs(offset), [1])

        do {
            _ = try await call("mail_messages_search", ["start": "2026-01-16", "end": "2026-01-15T00:00:00Z"])
            XCTFail("A start date after the end date must fail.")
        } catch {
            XCTAssertEqual(String(describing: error), "Invalid argument: start must be before end")
        }
    }

    func testDateOnlyRangeIncludesTheWholeLocalDay() async throws {
        let calendar = Calendar.current
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 15)))
        let expected = MailFixture.rows
            .filter { calendar.isDate($0.date, inSameDayAs: day) }
            .sorted { $0.date > $1.date }
            .map(\.rowID)

        let result = try await call("mail_messages_search", ["start": "2026-01-15", "end": "2026-01-15"])
        XCTAssertEqual(rowIDs(result), expected)
    }

    func testCursorPagesStayStableWhenMailArrives() async throws {
        let first = try await call("mail_messages_search", ["limit": 3])
        XCTAssertEqual(rowIDs(first), [3, 2, 1])
        let cursor = try XCTUnwrap(first.objectValue?["nextCursor"]?.stringValue)

        // Automatic checkpoints are off, so the new row is only in the write-ahead log.
        try fixture.insert(
            MailFixture.Row(
                rowID: 5,
                mailbox: 1,
                subject: "New arrival",
                sender: "dave@example.com",
                date: MailFixture.date("2026-01-17T09:00:00Z"),
                isRead: false
            )
        )

        let second = try await call("mail_messages_search", ["limit": 3, "cursor": .string(cursor)])
        XCTAssertEqual(rowIDs(second), [4])
        XCTAssertEqual(second.objectValue?["nextCursor"], .null)

        let fresh = try await call("mail_messages_search", ["limit": 3])
        XCTAssertEqual(rowIDs(fresh), [5, 3, 2])

        do {
            _ = try await call("mail_messages_search", ["cursor": "not a cursor"])
            XCTFail("A malformed cursor must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("cursor must be a nextCursor value"))
        }
    }

    func testReadReturnsTheMessageContent() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                From: alice@example.com
                Subject: Quarterly budget
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: text/plain; charset=utf-8

                The draft budget is attached.
                --b
                Content-Type: text/csv
                Content-Disposition: attachment; filename="budget.csv"

                item,amount
                --b--
                """
        )

        let search = try await call("mail_messages_search", ["subject": "quarterly"])
        let id = try XCTUnwrap(
            search.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue?["@id"]?.stringValue
        )
        XCTAssertEqual(id, "V10:1:1")

        let result = try await call("mail_messages_read", ["id": .string(id)])
        let content = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(content["@id"], "V10:1:1")
        XCTAssertEqual(content["text"], "The draft budget is attached.")
        XCTAssertEqual(content["encodingFormat"], "text/plain")
        XCTAssertEqual(
            content["attachment"]?.arrayValue,
            [["@id": "V10:1:1#0", "name": "budget.csv", "encodingFormat": "text/csv", "isStoredSeparately": false]]
        )
        let headers = try XCTUnwrap(content["headers"]?.arrayValue)
        XCTAssertTrue(headers.contains(["name": "Subject", "value": "Quarterly budget"]))

        let attachment = try await call("mail_attachment_read", ["id": "V10:1:1#0"])
        let file = try XCTUnwrap(attachment.objectValue)
        XCTAssertEqual(file["name"], "budget.csv")
        XCTAssertEqual(file["encodingFormat"], "text/csv")
        XCTAssertEqual(file["encoding"], "base64")
        let bytes = try XCTUnwrap(file["content"]?.stringValue.flatMap { Data(base64Encoded: $0) })
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "item,amount")
        XCTAssertEqual(file["contentSize"], .int(bytes.count))

        for (arguments, message) in [
            (["id": "V10:1:1"], "id must be an attachment @id"),
            (["id": "V10:1:1#1"], "no attachment at that index"),
            (["id": "V10:1:1#0", "maxBytes": 4], "larger than the limit"),
        ] as [([String: Value], String)] {
            do {
                _ = try await call("mail_attachment_read", arguments)
                XCTFail("\(arguments) must fail.")
            } catch {
                XCTAssertTrue(String(describing: error).contains(message), "\(error)")
            }
        }
    }

    func testReadReturnsTheHTMLVersionWhenAsked() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                Subject: Quarterly budget
                MIME-Version: 1.0
                Content-Type: multipart/alternative; boundary=a

                --a
                Content-Type: text/plain; charset=utf-8

                This email is best viewed in HTML.
                --a
                Content-Type: text/html; charset=utf-8

                <p>The budget meeting moved to Friday.</p>
                --a--
                """
        )

        let textResult = try await call("mail_messages_read", ["id": "V10:1:1"])
        let text = try XCTUnwrap(textResult.objectValue)
        XCTAssertEqual(text["text"], "This email is best viewed in HTML.")
        XCTAssertEqual(text["encodingFormat"], "text/plain")
        XCTAssertEqual(text["htmlAvailable"], true)

        let htmlResult = try await call("mail_messages_read", ["id": "V10:1:1", "format": "html"])
        let html = try XCTUnwrap(htmlResult.objectValue)
        XCTAssertEqual(html["text"], "<p>The budget meeting moved to Friday.</p>")
        XCTAssertEqual(html["encodingFormat"], "text/html")

        try fixture.writeMessage(rowID: 2, mime: "Message-ID: <message-2@example.com>\n\nPlain only")
        let plainResult = try await call("mail_messages_read", ["id": "V10:1:2"])
        let plain = try XCTUnwrap(plainResult.objectValue)
        XCTAssertEqual(plain["htmlAvailable"], false)
        do {
            _ = try await call("mail_messages_read", ["id": "V10:1:2", "format": "html"])
            XCTFail("A message without HTML must fail when HTML is requested.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("has no HTML body"))
        }
    }

    func testReadReturnsTheTextOfAPartialMessage() async throws {
        // Mail leaves the body of each part that it stores separately empty,
        // and records the original length in X-Apple-Content-Length.
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                Subject: Quarterly budget
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: multipart/related; boundary=r

                --r
                Content-Type: text/html; charset=utf-8

                <p>The draft budget is attached.</p><img src="cid:logo">
                --r
                Content-Type: image/png
                Content-Disposition: inline
                Content-Transfer-Encoding: base64
                Content-ID: <logo>
                X-Apple-Content-Length: 2978

                --r--

                --b
                Content-Type: application/pdf; name=budget.pdf
                Content-Disposition: attachment; filename=budget.pdf
                Content-Transfer-Encoding: base64
                X-Apple-Content-Length: 59336

                --b--
                """,
            isPartial: true
        )

        let result = try await call("mail_messages_read", ["id": "V10:1:1"])
        let content = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(content["text"], #"<p>The draft budget is attached.</p><img src="cid:logo">"#)
        XCTAssertEqual(content["encodingFormat"], "text/html")
        XCTAssertEqual(
            content["attachment"]?.arrayValue,
            [
                ["@id": "V10:1:1#0", "name": .null, "encodingFormat": "image/png", "isStoredSeparately": true],
                [
                    "@id": "V10:1:1#1", "name": "budget.pdf", "encodingFormat": "application/pdf",
                    "isStoredSeparately": true,
                ],
            ]
        )
    }

    func testReadFailsForAnotherMessageOrAMissingFile() async throws {
        // The file's Message-ID does not match the index row for message 2.
        try fixture.writeMessage(rowID: 2, mime: "Message-ID: <someone-else@example.com>\n\nBody")
        do {
            _ = try await call("mail_messages_read", ["id": "V10:1:2"])
            XCTFail("A file for another message must fail.")
        } catch {
            XCTAssertTrue(error is MailToolError)
        }

        do {
            _ = try await call("mail_messages_read", ["id": "V10:1:3"])
            XCTFail("A message without a file must fail.")
        } catch {
            XCTAssertTrue(error is MailToolError)
        }
    }

    private func call(_ tool: String, _ arguments: [String: Value] = [:]) async throws -> Value {
        let result = try await service.call(tool: tool, with: arguments)
        return try XCTUnwrap(result, "No tool is named \(tool).")
    }

    /// Returns the message row identifiers of a search result, in order.
    private func rowIDs(_ result: Value) -> [Int64] {
        (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["@id"]?.stringValue.flatMap(Envelope.Message.Identifier.init)?.rowID
        }
    }
}

/// Records the calls to the Mail app and sends nothing.
private final class RecordingMailScriptRunner: MailScriptRunning {
    private let state = OSAllocatedUnfairLock(initialState: (calls: [NSAppleScript.Subroutine](), answer: "done"))
    var calls: [NSAppleScript.Subroutine] { state.withLock { $0.calls } }

    func answer(_ answer: String) { state.withLock { $0.answer = answer } }

    func run(_ subroutine: NSAppleScript.Subroutine) async throws -> String {
        state.withLock {
            $0.calls.append(subroutine)
            return $0.answer
        }
    }
}

/// A synthetic Mail folder with one store, `V10`, one account, and two mailboxes.
///
/// The index uses WAL journal mode with automatic checkpoints off,
/// so rows stay in the write-ahead log while the writer connection is open.
/// As in Mail's index, `date_received` holds seconds since 1970.
/// Deinitialization closes the writer and removes the folder.
private final class MailFixture {
    struct Failure: Error {
        let message: String
    }

    /// A message row in the synthetic index.
    struct Row {
        let rowID: Int64
        let mailbox: Int64
        let subject: String
        let sender: String
        let date: Date
        let isRead: Bool
    }

    static let accountID = "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D"

    /// The messages in the index. Mailbox 1 is the inbox and mailbox 2 is the archive.
    static let rows = [
        Row(
            rowID: 1,
            mailbox: 1,
            subject: "Quarterly budget",
            sender: "alice@example.com",
            date: date("2026-01-15T09:00:00Z"),
            isRead: false
        ),
        Row(
            rowID: 2,
            mailbox: 1,
            subject: "Lunch plans",
            sender: "bob@example.com",
            date: date("2026-01-15T12:00:00Z"),
            isRead: true
        ),
        Row(
            rowID: 3,
            mailbox: 1,
            subject: "Budget follow-up",
            sender: "alice@example.com",
            date: date("2026-01-16T09:00:00Z"),
            isRead: false
        ),
        Row(
            rowID: 4,
            mailbox: 2,
            subject: "Old receipt",
            sender: "carol@example.com",
            date: date("2025-12-01T00:00:00Z"),
            isRead: true
        ),
    ]

    /// The Mail folder.
    let root: URL
    private var writer: OpaquePointer?

    /// The store directory.
    var version: URL { root.appendingPathComponent("V10") }
    /// The `.mbox` folder of the inbox, which Mail names after the account UUID.
    var inbox: URL { version.appendingPathComponent("\(Self.accountID)/INBOX.mbox") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mailData = version.appendingPathComponent("MailData")
        try FileManager.default.createDirectory(
            at: mailData.appendingPathComponent("Signatures"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: inbox.appendingPathComponent("Data/Messages"),
            withIntermediateDirectories: true
        )
        let accounts = [Self.accountID: ["AccountURL": "imap://alice%40example.com@imap.example.com"]]
        try PropertyListSerialization.data(fromPropertyList: accounts, format: .xml, options: 0)
            .write(to: mailData.appendingPathComponent("Signatures/AccountsMap.plist"))

        guard sqlite3_open(mailData.appendingPathComponent("Envelope Index").path, &writer) == SQLITE_OK else {
            throw Failure(message: "The index could not be created.")
        }
        try execute(
            """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, mailbox INTEGER, subject INTEGER, sender INTEGER, date_received INTEGER, read INTEGER, message_id TEXT);
            CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
            CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
            CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT);
            CREATE TABLE labels (message_id INTEGER, mailbox_id INTEGER);
            CREATE TABLE recipients (ROWID INTEGER PRIMARY KEY, message INTEGER, address INTEGER, type INTEGER, position INTEGER);
            INSERT INTO mailboxes VALUES (1, 'imap://\(Self.accountID)/INBOX'), (2, 'imap://\(Self.accountID)/Archive');
            """
        )
        for row in Self.rows {
            try insert(row)
        }
        // Message 1 goes to dave and erin, message 3 to dave only.
        try execute(
            """
            INSERT INTO addresses VALUES (101, 'dave@example.com'), (102, 'Erin@Example.com');
            INSERT INTO recipients (message, address, type, position) VALUES (1, 101, 0, 0), (1, 102, 1, 0), (3, 101, 0, 0);
            """
        )
    }

    deinit {
        sqlite3_close(writer)
        try? FileManager.default.removeItem(at: root)
    }

    /// Adds a message through the writer connection, with its own subject and address rows.
    func insert(_ row: Row) throws {
        try execute(
            """
            INSERT INTO subjects VALUES (\(row.rowID), '\(row.subject)');
            INSERT INTO addresses VALUES (\(row.rowID), '\(row.sender)');
            INSERT INTO messages VALUES (\(row.rowID), \(row.mailbox), \(row.rowID), \(row.rowID), \
            \(Int(row.date.timeIntervalSince1970)), \(row.isRead ? 1 : 0), 'message-\(row.rowID)@example.com');
            """
        )
    }

    /// Writes the `.emlx` file of an inbox message: a byte count, the MIME message, and a property list.
    /// - Parameter isPartial: Whether to write a `.partial.emlx` file, as Mail does
    ///   when it stores some parts of the message in separate files.
    func writeMessage(rowID: Int64, mime: String, isPartial: Bool = false) throws {
        let payload = Data(mime.utf8)
        let data = Data("\(payload.count)\n".utf8) + payload + Data("\n<plist version=\"1.0\"><dict/></plist>\n".utf8)
        let name = isPartial ? "\(rowID).partial.emlx" : "\(rowID).emlx"
        try data.write(to: inbox.appendingPathComponent("Data/Messages/\(name)"))
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
    }

    /// Returns the date for an ISO 8601 timestamp with a time zone.
    static func date(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: string) ?? .distantPast
    }
}
