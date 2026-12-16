import Envelope
import Foundation
import MCP

/// Turns an HTML body into readable text. Never loads remote content.
enum MailHTML {
    private static let hidden: Set<String> = ["head", "script", "style", "title", "noscript", "template"]
    private static let blocks: Set<String> = [
        "p", "div", "tr", "table", "ul", "ol", "li", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "hr", "pre",
        "dt", "dd", "center", "form",
    ]
    /// A message can nest elements without limit, and each level uses stack space.
    private static let maximumDepth = 400

    static func text(from html: String) -> String? {
        let options: XMLNode.Options = [.documentTidyHTML, .nodeLoadExternalEntitiesNever]
        guard let root = try? XMLDocument(xmlString: html, options: options).rootElement() else { return nil }
        var text = ""
        append(root, to: &text, depth: 0)

        // Marketing mail pads its preview text with invisible characters.
        let invisible = CharacterSet(charactersIn: "\u{200B}\u{200C}\u{FEFF}\u{00AD}\u{034F}")
        var lines: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let visible = String(String.UnicodeScalarView(line.unicodeScalars.filter { !invisible.contains($0) }))
            let words = visible.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !words.isEmpty || !(lines.last ?? "").isEmpty { lines.append(words) }
        }
        let result = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    private static func append(_ node: XMLNode, to text: inout String, depth: Int) {
        if node.kind == .text {
            text += (node.stringValue ?? "").split(omittingEmptySubsequences: false, whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            return
        }
        guard let element = node as? XMLElement, depth < maximumDepth else { return }
        let name = element.name?.lowercased() ?? ""
        let style = element.attribute(forName: "style")?.stringValue?.lowercased().filter { !$0.isWhitespace } ?? ""
        guard !hidden.contains(name), !style.contains("display:none") else { return }

        if name == "br" { text += "\n" }
        let isBlock = blocks.contains(name)
        if isBlock, !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        if name == "p" || name == "h1" || name == "h2" || name == "h3", !text.isEmpty { text += "\n" }
        if name == "li" { text += "- " }
        for child in element.children ?? [] { append(child, to: &text, depth: depth + 1) }
        if name == "td" || name == "th" { text += " " }
        if isBlock, !text.hasSuffix("\n") { text += "\n" }
    }
}

/// The ways to unsubscribe that a message's headers offer.
struct MailUnsubscribeOptions: Equatable, Sendable {
    /// The web link, if any.
    var url: URL?
    /// The address to write to, as a `mailto` link, if any.
    var mailto: String?
    /// Whether the sender accepts a request to ``url`` without a visit to a web page, as RFC 8058 defines.
    var isOneClick = false

    init?(headers: [(name: String, value: String)]) {
        func value(_ name: String) -> String? { headers.first { $0.name.lowercased() == name }?.value }
        guard let list = value("list-unsubscribe") else { return nil }
        // Each link is in angle brackets, and can have commas, or line breaks if it is long.
        for part in list.split(separator: "<").filter({ $0.contains(">") }) {
            let link = part.prefix { $0 != ">" }.filter { !$0.isWhitespace }
            if link.lowercased().hasPrefix("mailto:") {
                mailto = mailto ?? link
            } else if url == nil, let candidate = URL(string: link),
                ["https", "http"].contains(candidate.scheme?.lowercased())
            {
                url = candidate
            }
        }
        guard url != nil || mailto != nil else { return nil }
        let post = value("list-unsubscribe-post")?.filter { !$0.isWhitespace }.lowercased()
        isOneClick = post == "list-unsubscribe=one-click" && url.map(Self.isPublicHTTPS) == true
    }

    /// Whether iMCP can send a request to a link from a message.
    ///
    /// A message must not make iMCP reach this Mac or a device on the local network.
    static func isPublicHTTPS(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.port == nil || url.port == 443,
            let host = url.host?.lowercased(), host.contains("."), !host.contains(":")
        else { return false }
        let top = host.split(separator: ".").last ?? ""
        return !top.allSatisfy(\.isNumber) && !["local", "localhost", "internal", "lan", "home", "arpa"].contains(top)
    }

    var value: Value {
        [
            "oneClick": .bool(isOneClick),
            "url": url.map { .string($0.absoluteString) } ?? .null,
            "mailto": mailto.map(Value.string) ?? .null,
        ]
    }
}

/// Sends a one-click unsubscribe request. Tests use a stand-in that sends nothing.
protocol MailUnsubscribing: Sendable {
    /// Returns the HTTP status of the answer.
    func unsubscribe(at url: URL) async throws -> Int
}

struct HTTPMailUnsubscriber: MailUnsubscribing {
    /// RFC 8058 does not allow a redirect, and one could lead to the local network.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? { nil }
    }

    enum Failure: LocalizedError {
        case hostNotFound
        case notPublic

        var errorDescription: String? {
            switch self {
            case .hostNotFound: return "the server was not found"
            case .notPublic: return "the link leads to this Mac or a local network, so iMCP did not contact it"
            }
        }
    }

    /// Checks that every address of a host is on the public internet.
    static func checkIsPublic(host: String) throws {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, list != nil else { throw Failure.hostNotFound }
        defer { freeaddrinfo(list) }
        var next = list
        while let entry = next {
            let address = entry.pointee.ai_addr!
            switch entry.pointee.ai_family {
            case AF_INET:
                let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                guard isPublic(ip) else { throw Failure.notPublic }
            case AF_INET6:
                let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
                }
                // An IPv4 address can be inside an IPv6 one, as ::ffff:a.b.c.d or 64:ff9b::a.b.c.d.
                let ipv4 = bytes[12...].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                let isMapped = bytes[..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
                let isTranslated = Array(bytes[..<12]) == [0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0]
                // Public IPv6 addresses are in 2000::/3.
                guard bytes[0] & 0xe0 == 0x20 || ((isMapped || isTranslated) && isPublic(ipv4)) else {
                    throw Failure.notPublic
                }
            default: throw Failure.notPublic
            }
            next = entry.pointee.ai_next
        }
    }

    /// Whether an IPv4 address is outside the ranges for this Mac, local networks, carriers and multicast.
    private static func isPublic(_ ip: UInt32) -> Bool {
        let blocked: [(UInt32, Int)] = [
            (0x0000_0000, 8), (0x0a00_0000, 8), (0x6440_0000, 10), (0x7f00_0000, 8), (0xa9fe_0000, 16),
            (0xac10_0000, 12), (0xc0a8_0000, 16), (0xe000_0000, 3),
        ]
        return !blocked.contains { ip >> (32 - UInt32($0.1)) == $0.0 >> (32 - UInt32($0.1)) }
    }

    func unsubscribe(at url: URL) async throws -> Int {
        try Self.checkIsPublic(host: url.host ?? "")
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("List-Unsubscribe=One-Click".utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.bytes(for: request, delegate: NoRedirects())
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }
}

extension MailService {
    @ToolBuilder var unsubscribeTools: [Tool] {
        Tool(
            name: "mail_unsubscribe",
            description:
                "Unsubscribe the user from the mailing list that sent an email. Use only when the user asks to unsubscribe from that sender. If the email supports one-click unsubscribe, contacts the sender's server and reports its answer. Otherwise contacts nobody and returns the link or address for the user. The request tells the sender that the address is in use, so do not use it for spam from unknown senders. Does not move the email.",
            inputSchema: .object(
                properties: ["id": .string(description: "Message identifier from mail_messages_search")],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Unsubscribe from Mail",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: true
            )
        ) { arguments in
            let id = try Self.messageIdentifier(arguments["id"] ?? .null)
            let content = try await self.withStore { store in try await store.content(for: id) }
            guard let options = MailUnsubscribeOptions(headers: content.headers.map { ($0.name, $0.value) }) else {
                let result: Value = [
                    "status": "notOffered",
                    "description":
                        "The email does not name a way to unsubscribe. Its text may have a link: read it with format html.",
                ]
                return result
            }
            func result(_ status: String, _ description: String) -> Value {
                ["status": .string(status), "unsubscribe": options.value, "description": .string(description)]
            }
            guard options.isOneClick, let url = options.url else {
                return result(
                    "needsUser",
                    "Nobody was contacted: the email does not support one-click unsubscribe. Give the user the link or address."
                )
            }
            let code: Int
            do {
                code = try await self.unsubscriber.unsubscribe(at: url)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return result(
                    "failed",
                    "The request did not get an answer: \(error.localizedDescription). Give the user the link."
                )
            }
            guard (200 ..< 300).contains(code) else {
                return result("refused", "The sender's server answered with HTTP \(code). Give the user the link.")
            }
            return result(
                "accepted",
                "The sender's server accepted the request. Senders can take some days to stop."
            )
        }
    }
}
