import Foundation
import MinieCore
import Synchronization

/// One HTTP GET as the fetch tool sees it. The transport follows only the redirects `allowRedirect` accepts and
/// stops reading at `limit` bytes.
public struct HTTPResponse: Sendable, Hashable {
    public var url: URL
    public var status: Int
    public var headers: [String: String]
    public var body: Data
    public var truncated: Bool
    /// Set when a redirect was refused: where it pointed.
    public var refusedRedirect: URL?

    public init(url: URL, status: Int, headers: [String: String], body: Data, truncated: Bool, refusedRedirect: URL? = nil) {
        self.url = url
        self.status = status
        self.headers = headers
        self.body = body
        self.truncated = truncated
        self.refusedRedirect = refusedRedirect
    }

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

public protocol HTTPTransport: Sendable {
    func get(_ url: URL, limit: Int, allowRedirect: @escaping @Sendable (URL, URL) -> Bool) async throws -> HTTPResponse
}

/// `GET` of one web page, read as text (spec §15.5). External retrieval from the page's host: asked before by
/// default, host-scoped when approved for the session. HTTPS by default; local and private addresses refused,
/// also when a public name resolves to one; redirects followed only within the same site (another site is a new
/// destination and needs its own call and approval); no cookies, cache or stored credentials; size and time
/// limits; only text content types. HTML becomes readable text outside the model.
public struct FetchURLTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var url: String
        /// Bytes read at most; 0 takes `defaultLimit`.
        @Default public var maxBytes: Int

        public init(url: String, maxBytes: Int = 0) {
            self.url = url
            self.maxBytes = maxBytes
        }
    }

    public static let defaultLimit = 2 << 20

    public let descriptor = ToolDescriptor(
        name: "web.fetch",
        purpose: "Read a web page over HTTPS as text.",
        capability: .http,
        maximumRisk: .external,
        retrySafety: .readOnly,
        timeout: .seconds(30)
    )

    let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSessionTransport()) {
        self.transport = transport
    }

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        let url = try WebAddress.parse(arguments.url)
        return ToolEffects(effects: .externalRetrieval, hosts: [url.host ?? ""], reasons: ["reads a page from \(url.host ?? "the web"); only the address is sent"])
    }

    public func describe(_ arguments: Arguments) -> String {
        (try? WebAddress.parse(arguments.url).absoluteString) ?? arguments.url
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<WebPage> {
        let url = try WebAddress.parse(arguments.url)
        let limit = arguments.maxBytes > 0 ? arguments.maxBytes : Self.defaultLimit
        let response = try await transport.get(url, limit: limit, allowRedirect: WebAddress.isSameSite)
        if let location = response.refusedRedirect {
            throw TaskFailure(
                .toolExecutionFailed,
                "\(url.absoluteString) redirects to \(location.absoluteString), another site; fetch that address to follow it (it needs its own approval).",
                details: ["location": location.absoluteString]
            )
        }
        let page = try Self.page(from: response, requested: url)
        var warnings: [TaskWarning] = []
        if page.truncated { warnings.append(.truncated("The page was cut at \(limit) bytes.")) }
        return ToolOutcome(
            page,
            sources: [SourceReference(kind: .http, identity: page.url, retrievedAt: Date(), title: page.title)],
            truncation: page.truncated ? Truncation(originalSize: nil, retainedRange: 0 ... max(0, response.body.count - 1), continuation: nil) : nil,
            warnings: warnings
        )
    }

    /// Text types the extractor reads; anything else (images, PDFs, archives) is refused rather than guessed at.
    static let textTypes: Set<String> = [
        "text/html", "application/xhtml+xml", "text/plain", "text/markdown", "text/csv", "text/xml", "application/xml",
        "application/json", "application/ld+json", "application/rss+xml", "application/atom+xml", "text/css", "text/javascript",
        "application/javascript",
    ]

    static func page(from response: HTTPResponse, requested: URL) throws -> WebPage {
        let contentType = response.header("Content-Type")
        let mediaType = contentType?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        if let mediaType, !textTypes.contains(mediaType), !mediaType.hasPrefix("text/") {
            throw TaskFailure(.invalidInput, "\(response.url.absoluteString) is \(mediaType), not a text page.", details: ["contentType": mediaType])
        }
        guard let text = decode(response.body, contentType: contentType) else {
            throw TaskFailure(.invalidInput, "\(response.url.absoluteString) did not return readable text.")
        }
        let isHTML = mediaType.map { $0.contains("html") } ?? text.prefix(512).lowercased().contains("<html")
        let extract = isHTML ? HTMLText.extract(text, baseURL: response.url) : HTMLText.Extract(title: nil, text: text, links: [], needsJavaScript: false)
        if response.status >= 400, extract.text.isEmpty {
            throw TaskFailure(.toolExecutionFailed, "\(response.url.absoluteString) answered HTTP \(response.status).", details: ["status": String(response.status)])
        }
        return WebPage(
            requestedURL: requested.absoluteString,
            url: response.url.absoluteString,
            status: response.status,
            contentType: mediaType,
            title: extract.title,
            text: extract.text,
            links: extract.links,
            bytes: response.body.count,
            truncated: response.truncated,
            needsJavaScript: extract.needsJavaScript
        )
    }

    /// The body in the charset the server named, else UTF-8, else Latin-1 for text that is not valid UTF-8.
    static func decode(_ data: Data, contentType: String?) -> String? {
        if data.prefix(4096).contains(0) { return nil }
        if let charset = contentType?.split(separator: ";").dropFirst().lazy.map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { $0.lowercased().hasPrefix("charset=") })?.dropFirst("charset=".count).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) {
            let encoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if encoding != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding)))
            {
                return text
            }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }
}

/// The real transport: an ephemeral `URLSession` without cookies, cache or credentials; addresses checked against
/// the private-network rule before connecting and on every redirect.
public struct URLSessionTransport: HTTPTransport {
    public static let userAgent = "Minie/\(MinieRelease.version) (on-device assistant for macOS)"
    public static let maxRedirects = 5

    public init() {}

    public func get(_ url: URL, limit: Int, allowRedirect: @escaping @Sendable (URL, URL) -> Bool) async throws -> HTTPResponse {
        if let host = url.host { try await Self.checkAddresses(host) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.httpAdditionalHeaders = [
            "User-Agent": Self.userAgent,
            "Accept": "text/html,application/xhtml+xml,text/plain;q=0.9,application/json;q=0.8,*/*;q=0.1",
        ]
        let guardian = RedirectGuard(allow: allowRedirect)
        let session = URLSession(configuration: configuration, delegate: guardian, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse else {
            throw TaskFailure(.toolExecutionFailed, "\(url.absoluteString) did not answer over HTTP.")
        }
        var body = Data()
        var truncated = false
        for try await byte in bytes {
            if body.count >= limit {
                truncated = true
                break
            }
            body.append(byte)
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let key = key as? String { headers[key] = "\(value)" }
        }
        let refused = (300 ..< 400).contains(http.statusCode) ? http.value(forHTTPHeaderField: "Location").flatMap { URL(string: $0, relativeTo: http.url ?? url)?.absoluteURL } : nil
        return HTTPResponse(url: http.url ?? url, status: http.statusCode, headers: headers, body: body, truncated: truncated, refusedRedirect: refused)
    }

    static func checkAddresses(_ host: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global().async {
                do {
                    try WebAddress.requirePublicAddresses(host)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Follows a redirect only when the tool's rule accepts it and the new host is public; refusing returns the
    /// redirect response itself, which the tool reports.
    final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        let allow: @Sendable (URL, URL) -> Bool
        private let count = Counter()

        init(allow: @escaping @Sendable (URL, URL) -> Bool) {
            self.allow = allow
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let from = response.url ?? task.originalRequest?.url, let to = request.url, count.next() <= URLSessionTransport.maxRedirects,
                  allow(from, to), let host = to.host, !WebAddress.isLocal(host: host), (try? WebAddress.requirePublicAddresses(host)) != nil
            else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    final class Counter: Sendable {
        private let value = Mutex(0)
        func next() -> Int { value.withLock { $0 += 1; return $0 } }
    }
}
