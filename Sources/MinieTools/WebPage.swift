import Darwin
import Foundation
import MinieCore

/// A web page read as text, by `FetchURLTool` (HTTP) or `BrowserPageTool` (rendered by Safari).
public struct WebPage: Codable, Sendable, Hashable {
    public struct Link: Codable, Sendable, Hashable {
        public var text: String
        public var url: String

        public init(text: String, url: String) {
            self.text = text
            self.url = url
        }
    }

    /// The address that was asked for, and the one the content came from after redirects.
    public var requestedURL: String
    public var url: String
    public var status: Int?
    public var contentType: String?
    public var title: String?
    public var text: String
    @Default public var links: [Link]
    /// Bytes received (HTTP) or characters of rendered text (browser).
    public var bytes: Int
    /// The response was cut at the size limit.
    public var truncated: Bool
    /// The page is mostly script: its text needs a browser (`open_page`).
    public var needsJavaScript: Bool

    public init(requestedURL: String, url: String, status: Int?, contentType: String?, title: String?, text: String, links: [Link], bytes: Int, truncated: Bool, needsJavaScript: Bool) {
        self.requestedURL = requestedURL
        self.url = url
        self.status = status
        self.contentType = contentType
        self.title = title
        self.text = text
        self.links = links
        self.bytes = bytes
        self.truncated = truncated
        self.needsJavaScript = needsJavaScript
    }

    /// Title, address and text, as `minie fetch` prints it.
    public var summary: String {
        var lines: [String] = []
        if let title, !title.isEmpty { lines.append("# \(title)") }
        lines.append(url + (status.map { $0 == 200 ? "" : " (HTTP \($0))" } ?? ""))
        lines.append("")
        lines.append(text.isEmpty ? "[no text]" : text)
        if truncated { lines.append("\n[page truncated at the size limit]") }
        if needsJavaScript { lines.append("\n[the page needs JavaScript for its content; open it in Safari (minie fetch --browser)]") }
        return lines.joined(separator: "\n")
    }
}

/// Which web addresses Minie may contact (spec §15.5): HTTPS by default, HTTP and HTTPS only, no credentials in
/// the address, and never the local machine or a private network.
public enum WebAddress {
    /// Parses `text` into a fetchable URL; a bare "example.com/page" gets `https://`.
    public static func parse(_ text: String) throws(TaskFailure) -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>\"'")))
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let components = URLComponents(string: withScheme), let url = components.url,
              let scheme = components.scheme?.lowercased(), let host = components.host, !host.isEmpty
        else {
            throw TaskFailure(.invalidInput, "\(text.debugDescription) is not a web address.")
        }
        guard scheme == "https" || scheme == "http" else {
            throw TaskFailure(.invalidInput, "Only http and https addresses can be fetched, not \(scheme).")
        }
        guard components.user == nil, components.password == nil else {
            throw TaskFailure(.invalidInput, "Web addresses with a user name or password are not fetched.")
        }
        if isLocal(host: host) {
            throw TaskFailure(.permissionDenied, "\(host) is on this Mac or a private network; Minie does not fetch local addresses.", details: ["policy": "privateNetwork"])
        }
        return url
    }

    /// Loopback, private, link-local and local-only names and addresses.
    public static func isLocal(host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || host.hasSuffix(".internal")
            || host.hasSuffix(".home.arpa") || host.hasSuffix(".lan") || !host.contains(".") && !host.contains(":")
        {
            return true
        }
        return isPrivateAddress(host)
    }

    /// Whether an IPv4 or IPv6 literal is loopback, private, link-local, shared, multicast or unspecified.
    public static func isPrivateAddress(_ literal: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, literal, &v4) == 1 {
            return isPrivate(v4: UInt32(bigEndian: v4.s_addr))
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, literal, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        if bytes.allSatisfy({ $0 == 0 }) || (bytes[0 ..< 15].allSatisfy { $0 == 0 } && bytes[15] == 1) { return true }
        if bytes[0] & 0xFE == 0xFC || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80) || bytes[0] == 0xFF { return true }
        // IPv4-mapped (::ffff:a.b.c.d).
        if bytes[0 ..< 10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
            return isPrivate(v4: UInt32(bytes[12]) << 24 | UInt32(bytes[13]) << 16 | UInt32(bytes[14]) << 8 | UInt32(bytes[15]))
        }
        return false
    }

    private static func isPrivate(v4 address: UInt32) -> Bool {
        let ranges: [(UInt32, UInt32)] = [
            (0x0000_0000, 8), (0x0A00_0000, 8), (0x6440_0000, 10), (0x7F00_0000, 8), (0xA9FE_0000, 16),
            (0xAC10_0000, 12), (0xC000_0000, 24), (0xC0A8_0000, 16), (0xC612_0000, 15), (0xE000_0000, 4), (0xF000_0000, 4),
        ]
        return ranges.contains { base, bits in address >> (32 - bits) == base >> (32 - bits) }
    }

    /// Resolves `host` and refuses when any address is local, so a public name cannot lead to this Mac or the
    /// local network (DNS rebinding). Blocking; call off the cooperative pool.
    static func requirePublicAddresses(_ host: String) throws(TaskFailure) {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else {
            throw TaskFailure(.toolExecutionFailed, "Could not resolve \(host).", details: ["host": host])
        }
        defer { freeaddrinfo(first) }
        var entry: UnsafeMutablePointer<addrinfo>? = first
        while let current = entry {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(current.pointee.ai_addr, current.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                let address = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self).split(separator: "%").first.map(String.init) ?? ""
                if isPrivateAddress(address) {
                    throw TaskFailure(.permissionDenied, "\(host) points to a local or private address (\(address)); Minie does not fetch local addresses.", details: ["policy": "privateNetwork"])
                }
            }
            entry = current.pointee.ai_next
        }
    }

    /// Redirects that stay on the same site: the same host (or its `www.` twin), never from HTTPS down to HTTP.
    /// Anything else is a new destination that needs its own approval.
    public static func isSameSite(_ from: URL, _ to: URL) -> Bool {
        guard let fromHost = from.host?.lowercased(), let toHost = to.host?.lowercased(),
              let toScheme = to.scheme?.lowercased(), toScheme == "https" || toScheme == "http"
        else { return false }
        if from.scheme?.lowercased() == "https", toScheme == "http" { return false }
        func bare(_ host: String) -> String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
        return bare(fromHost) == bare(toHost)
    }
}

/// Readable text from HTML, outside the model (spec §15.5): scripts, styles and markup dropped, headings, list
/// items and paragraphs kept as lines, entities decoded, links collected. The page's `<main>` or `<article>` is
/// preferred when it holds most of the text, which leaves out navigation and footers.
public enum HTMLText {
    public struct Extract: Hashable, Sendable {
        public var title: String?
        public var text: String
        public var links: [WebPage.Link]
        public var needsJavaScript: Bool
    }

    public static let maxLinks = 40

    public static func extract(_ html: String, baseURL: URL) -> Extract {
        var source = replacing(#"<!--.*?-->"#, in: html, with: " ")
        let title = firstMatch(#"<title[^>]*>(.*?)</title>"#, in: source).map { collapse(decodeEntities(stripTags($0))) }
        for tag in ["script", "style", "noscript", "svg", "template", "iframe", "canvas", "head", "title", "select", "button"] {
            source = replacing("<\(tag)\\b[^>]*>.*?</\(tag)>", in: source, with: " ")
        }
        let scripts = html.components(separatedBy: "<script").count - 1
        var body = firstMatch(#"<body[^>]*>(.*)</body>"#, in: source) ?? source
        if let main = firstMatch(#"<main\b[^>]*>(.*?)</main>"#, in: body) ?? firstMatch(#"<article\b[^>]*>(.*?)</article>"#, in: body),
           stripTags(main).count * 2 >= stripTags(body).count
        {
            body = main
        }
        let links = collectLinks(body, baseURL: baseURL)
        var text = body
        text = replacing(#"<h1\b[^>]*>"#, in: text, with: "\n\n# ")
        text = replacing(#"<h2\b[^>]*>"#, in: text, with: "\n\n## ")
        text = replacing(#"<h[3-6]\b[^>]*>"#, in: text, with: "\n\n### ")
        text = replacing(#"<li\b[^>]*>"#, in: text, with: "\n- ")
        text = replacing(#"<(td|th)\b[^>]*>"#, in: text, with: " | ")
        text = replacing(#"<br\s*/?>"#, in: text, with: "\n")
        text = replacing(#"</?(p|div|section|article|header|footer|nav|aside|main|ul|ol|table|tr|blockquote|pre|dl|dt|dd|figure|figcaption|form|hr|h[1-6])\b[^>]*>"#, in: text, with: "\n")
        text = collapse(decodeEntities(stripTags(text)))
        let needsJavaScript = text.count < 200 && (scripts >= 3 || html.range(of: "enable javascript", options: .caseInsensitive) != nil)
        return Extract(title: title?.isEmpty == true ? nil : title, text: text, links: links, needsJavaScript: needsJavaScript)
    }

    private static func collectLinks(_ html: String, baseURL: URL) -> [WebPage.Link] {
        guard let expression = try? NSRegularExpression(pattern: #"<a\b[^>]*?href\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))[^>]*>(.*?)</a>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let range = NSRange(html.startIndex..., in: html)
        var seen = Set<String>()
        var links: [WebPage.Link] = []
        for match in expression.matches(in: html, range: range) {
            let href = (1 ... 3).lazy.compactMap { Range(match.range(at: $0), in: html).map { String(html[$0]) } }.first ?? ""
            guard let text = Range(match.range(at: 4), in: html).map({ collapse(decodeEntities(stripTags(String(html[$0])))) }),
                  !text.isEmpty, !href.hasPrefix("#"),
                  let url = URL(string: decodeEntities(href), relativeTo: baseURL)?.absoluteURL,
                  let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  seen.insert(url.absoluteString).inserted
            else { continue }
            links.append(WebPage.Link(text: String(text.prefix(120)), url: url.absoluteString))
            if links.count == maxLinks { break }
        }
        return links
    }

    static func stripTags(_ html: String) -> String {
        replacing(#"<[^>]*>"#, in: html, with: "")
    }

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "mdash": "—", "ndash": "–",
        "hellip": "…", "copy": "©", "reg": "®", "trade": "™", "laquo": "«", "raquo": "»", "ldquo": "“", "rdquo": "”",
        "lsquo": "‘", "rsquo": "’", "bull": "•", "middot": "·", "times": "×", "euro": "€", "pound": "£", "yen": "¥",
        "cent": "¢", "deg": "°", "para": "¶", "sect": "§", "shy": "", "zwj": "", "zwnj": "",
    ]

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        guard let expression = try? NSRegularExpression(pattern: #"&(#[0-9]+|#[xX][0-9a-fA-F]+|[a-zA-Z]+);"#) else { return text }
        var result = ""
        var last = text.startIndex
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let whole = Range(match.range, in: text), let nameRange = Range(match.range(at: 1), in: text) else { continue }
            result += text[last ..< whole.lowerBound]
            let name = String(text[nameRange])
            if name.hasPrefix("#") {
                let digits = name.dropFirst()
                let value = digits.first == "x" || digits.first == "X" ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
                result += value.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? String(text[whole])
            } else {
                result += namedEntities[name.lowercased()] ?? String(text[whole])
            }
            last = whole.upperBound
        }
        return result + text[last...]
    }

    /// Spaces collapsed within lines, blank lines at most one in a row, ends trimmed.
    static func collapse(_ text: String) -> String {
        var lines: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\u{00A0}" })
            let joined = words.joined(separator: " ")
            if joined.isEmpty, lines.last?.isEmpty ?? true { continue }
            lines.append(joined)
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    private static func replacing(_ pattern: String, in text: String, with template: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return text }
        return expression.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: NSRegularExpression.escapedTemplate(for: template))
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }
}
