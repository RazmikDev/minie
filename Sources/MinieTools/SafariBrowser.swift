import Darwin
import Foundation
import MinieCore

/// Reads a web page rendered by Safari, for pages whose content needs JavaScript (spec §15.6). It drives
/// `safaridriver` (WebDriver): each read is its own automation session, a separate Safari window with a clean
/// profile (no cookies, no logins), locked against input while it runs and closed afterwards. It only loads and
/// reads: no clicks, typing or form submission.
///
/// Browser access is its own permission, separate from HTTP retrieval. The page's scripts and subresources can
/// contact other hosts, which cannot be confined, so the tool refuses under any network scope narrower than
/// `any` (domain-restricted or search-only sessions).
public struct BrowserPageTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var url: String

        public init(url: String) {
            self.url = url
        }
    }

    public static let driver = "/usr/bin/safaridriver"

    public let descriptor = ToolDescriptor(
        name: "web.browser",
        purpose: "Open a web page in a Safari automation window and read its rendered text.",
        capability: .browser,
        maximumRisk: .external,
        retrySafety: .readOnly,
        timeout: .seconds(60)
    )

    public init() {}

    public func availability() async -> CapabilityState {
        FileManager.default.isExecutableFile(atPath: Self.driver) ? .available : .unavailable(reason: "safaridriver is not installed")
    }

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        let url = try WebAddress.parse(arguments.url)
        return ToolEffects(effects: .externalRetrieval, hosts: [url.host ?? ""], reasons: [
            "opens the page in a Safari automation window (clean profile, no cookies or logins)",
            "the page's own scripts run and may contact other sites",
        ])
    }

    public func describe(_ arguments: Arguments) -> String {
        (try? WebAddress.parse(arguments.url).absoluteString) ?? arguments.url
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<WebPage> {
        guard case .any = context.policy.network.scope else {
            throw TaskFailure(.permissionDenied, "Safari cannot be limited to approved sites, so pages are not opened in it under this network policy.", details: ["policy": "network"])
        }
        let url = try WebAddress.parse(arguments.url)
        let rendered = try await SafariSessions.shared.withSession { session in
            try await session.navigate(to: url)
            return try await session.readSettledPage()
        }
        let finalURL = URL(string: rendered.url) ?? url
        var warnings: [TaskWarning] = []
        if !WebAddress.isSameSite(url, finalURL) {
            warnings.append(TaskWarning("redirected", "\(url.absoluteString) led to \(rendered.url), another site."))
        }
        let text = HTMLText.collapse(rendered.text)
        let links = rendered.links.compactMap { pair -> WebPage.Link? in
            guard pair.count == 2, let target = URL(string: pair[1]), ["http", "https"].contains(target.scheme?.lowercased() ?? "") else { return nil }
            let label = HTMLText.collapse(pair[0])
            return label.isEmpty ? nil : WebPage.Link(text: String(label.prefix(120)), url: pair[1])
        }
        var seen = Set<String>()
        let page = WebPage(
            requestedURL: url.absoluteString,
            url: rendered.url,
            status: nil,
            contentType: "text/html",
            title: rendered.title.isEmpty ? nil : rendered.title,
            text: text,
            links: Array(links.filter { seen.insert($0.url).inserted }.prefix(HTMLText.maxLinks)),
            bytes: text.utf8.count,
            truncated: false,
            needsJavaScript: false
        )
        return ToolOutcome(page, sources: [SourceReference(kind: .http, identity: page.url, retrievedAt: Date(), title: page.title)], warnings: warnings)
    }
}

/// What the page script returns.
struct RenderedPage: Codable, Sendable {
    var title: String
    var url: String
    var text: String
    var links: [[String]]
}

/// One Safari automation session at a time per process: Safari pairs with a single WebDriver session, so reads
/// queue here instead of failing against each other.
actor SafariSessions {
    static let shared = SafariSessions()

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withSession<T: Sendable>(_ body: @Sendable (WebDriverSession) async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        let driver = try await SafariDriverProcess.start()
        do {
            let session = try await WebDriverSession.create(port: driver.port)
            do {
                let value = try await withTaskCancellationHandler {
                    try await body(session)
                } onCancel: {
                    driver.stop()
                }
                await session.delete()
                driver.stop()
                return value
            } catch {
                await session.delete()
                throw error
            }
        } catch {
            driver.stop()
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

/// A `safaridriver` child on a free local port, stopped when the read ends.
final class SafariDriverProcess: Sendable {
    let port: Int
    private let pid: pid_t

    private init(port: Int, pid: pid_t) {
        self.port = port
        self.pid = pid
    }

    static func start() async throws -> SafariDriverProcess {
        let port = try freePort()
        let null = open("/dev/null", O_RDWR)
        defer { close(null) }
        let pid = try ProcessRunner.spawn(
            ProcessSpec(executable: BrowserPageTool.driver, arguments: ["-p", String(port)], workingDirectory: NSTemporaryDirectory(), environment: ProcessEnvironment.minimal()),
            stdout: null,
            stderr: null
        )
        let process = SafariDriverProcess(port: port, pid: pid)
        // The driver answers /status once it listens.
        for _ in 0 ..< 50 {
            if (try? await WebDriverSession.request("GET", "/status", port: port)) != nil { return process }
            try? await Task.sleep(for: .milliseconds(100))
        }
        process.stop()
        throw TaskFailure(.toolUnavailable, "safaridriver did not start.")
    }

    func stop() {
        killpg(pid, SIGTERM)
        Thread.detachNewThread { [pid] in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        }
    }

    private static func freePort() throws -> Int {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw TaskFailure(.toolExecutionFailed, "No local port for safaridriver.") }
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, length) == 0 && getsockname(socket, $0, &length) == 0 }
        }
        guard bound else { throw TaskFailure(.toolExecutionFailed, "No local port for safaridriver.") }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}

/// The few WebDriver commands a read needs, over the driver's local HTTP endpoint.
struct WebDriverSession: Sendable {
    let port: Int
    let id: String

    private struct Envelope<Value: Decodable>: Decodable { var value: Value }
    private struct Failure: Decodable { var error: String; var message: String }
    private struct Created: Decodable { var sessionId: String }
    private struct Empty: Decodable {}

    static func create(port: Int) async throws -> WebDriverSession {
        let body: JSONValue = .object(["capabilities": .object(["alwaysMatch": .object(["browserName": .string("safari")])])])
        let data = try await request("POST", "/session", port: port, body: body)
        let created = try decode(Created.self, from: data)
        let session = WebDriverSession(port: port, id: created.sessionId)
        _ = try await request("POST", "/session/\(created.sessionId)/timeouts", port: port, body: .object(["pageLoad": .number(30_000), "script": .number(10_000)]))
        return session
    }

    func navigate(to url: URL) async throws {
        _ = try await Self.request("POST", "/session/\(id)/url", port: port, body: .object(["url": .string(url.absoluteString)]))
    }

    static let readScript = """
    const links = Array.from(document.querySelectorAll('a[href]')).slice(0, 200)
        .map(a => [(a.innerText || a.textContent || '').trim().slice(0, 200), a.href]);
    return { title: document.title || '', url: location.href, text: document.body ? document.body.innerText : '', links: links };
    """

    /// Reads the page once its text stops growing (scripts that render after load), within about five seconds.
    func readSettledPage() async throws -> RenderedPage {
        var page = try await read()
        for _ in 0 ..< 10 {
            try await Task.sleep(for: .milliseconds(500))
            let next = try await read()
            defer { page = next }
            if next.text.count == page.text.count, !next.text.isEmpty { return next }
        }
        return page
    }

    private func read() async throws -> RenderedPage {
        let data = try await Self.request("POST", "/session/\(id)/execute/sync", port: port, body: .object(["script": .string(Self.readScript), "args": .array([])]))
        return try Self.decode(RenderedPage.self, from: data)
    }

    func delete() async {
        _ = try? await Self.request("DELETE", "/session/\(id)", port: port)
    }

    static func request(_ method: String, _ path: String, port: Int, body: JSONValue? = nil) async throws -> Data {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { throw TaskFailure(.toolExecutionFailed, "Bad WebDriver path \(path).") }
        var request = URLRequest(url: url, timeoutInterval: 45)
        request.httpMethod = method
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw failure(from: data, status: http.statusCode)
        }
        return data
    }

    static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        do {
            return try JSONDecoder().decode(Envelope<Value>.self, from: data).value
        } catch {
            throw TaskFailure(.toolExecutionFailed, "Safari returned an unexpected answer.")
        }
    }

    /// A WebDriver error as a task failure; remote automation switched off is a setup step, not a crash.
    static func failure(from data: Data, status: Int) -> TaskFailure {
        let failure = (try? JSONDecoder().decode(Envelope<Failure>.self, from: data))?.value
        let message = failure?.message ?? "HTTP \(status)"
        if message.range(of: "remote automation", options: .caseInsensitive) != nil {
            return TaskFailure(
                .toolUnavailable,
                "Safari's remote automation is off. Turn it on once: run `safaridriver --enable` (asks for an administrator password), or in Safari open Settings → Advanced, show features for web developers, then Develop → Allow Remote Automation.",
                details: ["setup": "safaridriver --enable"],
                recovery: .userAction
            )
        }
        if failure?.error == "session not created" {
            return TaskFailure(.toolExecutionFailed, "Safari could not start an automation session: \(message)", recovery: .userAction)
        }
        return TaskFailure(.toolExecutionFailed, "Safari: \(message)")
    }
}
