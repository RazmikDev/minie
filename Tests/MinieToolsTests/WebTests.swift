import Foundation
import MinieTesting
import Synchronization
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieWorkflows

@Suite struct WebAddressTests {
    @Test func bareAddressesGetHTTPSAndOnlyWebSchemesPass() throws {
        #expect(try WebAddress.parse("example.com/docs").absoluteString == "https://example.com/docs")
        #expect(try WebAddress.parse(" <https://example.com/a?b=1> ").absoluteString == "https://example.com/a?b=1")
        #expect(throws: TaskFailure.self) { try WebAddress.parse("ftp://example.com/file") }
        #expect(throws: TaskFailure.self) { try WebAddress.parse("https://user:secret@example.com/") }
        #expect(throws: TaskFailure.self) { try WebAddress.parse("not a url") }
    }

    @Test func localAndPrivateDestinationsAreRefused() {
        for address in ["http://localhost:8080", "http://127.0.0.1/", "http://10.0.0.5/", "http://192.168.1.1/", "http://172.20.0.1/", "http://169.254.169.254/latest", "http://[::1]/", "http://printer.local/", "http://intranet/", "http://[fd00::1]/", "http://100.64.0.1/"] {
            do {
                _ = try WebAddress.parse(address)
                Issue.record("\(address) should be refused")
            } catch {
                #expect(error.code == .permissionDenied, "\(address)")
            }
        }
        #expect(!WebAddress.isLocal(host: "example.com"))
        #expect(!WebAddress.isPrivateAddress("93.184.215.14"))
        #expect(WebAddress.isPrivateAddress("::ffff:10.1.2.3"))
    }

    @Test func redirectsStayOnTheSameSite() throws {
        let page = try #require(URL(string: "https://example.com/a"))
        #expect(WebAddress.isSameSite(page, URL(string: "https://www.example.com/b")!))
        #expect(WebAddress.isSameSite(URL(string: "http://example.com/a")!, URL(string: "https://example.com/a")!))
        #expect(!WebAddress.isSameSite(page, URL(string: "http://example.com/a")!), "never down from HTTPS")
        #expect(!WebAddress.isSameSite(page, URL(string: "https://evil.example.net/")!))
    }
}

@Suite struct HTMLTextTests {
    let base = URL(string: "https://example.com/docs/")!

    @Test func extractsReadableTextTitleAndLinks() {
        let html = """
        <html><head><title>Guide &amp; Notes</title><style>body{color:red}</style><script>var secret = 1;</script></head>
        <body><nav><a href="/">Home</a></nav>
        <h1>Install</h1><p>Run <code>make</code>&nbsp;then&hellip;</p>
        <ul><li>one</li><li>two &#8212; <a href="step2.html">next step</a></li></ul>
        <!-- hidden comment --><table><tr><td>a</td><td>b</td></tr></table>
        </body></html>
        """
        let extract = HTMLText.extract(html, baseURL: base)
        #expect(extract.title == "Guide & Notes")
        #expect(extract.text.contains("# Install"))
        #expect(extract.text.contains("Run make then…"))
        #expect(extract.text.contains("- one\n- two — next step"))
        #expect(extract.text.contains("| a | b"))
        #expect(!extract.text.contains("secret") && !extract.text.contains("color:red") && !extract.text.contains("hidden comment"))
        #expect(extract.links.map(\.url) == ["https://example.com/", "https://example.com/docs/step2.html"])
        #expect(!extract.needsJavaScript)
    }

    @Test func prefersTheMainContentOverNavigation() {
        let html = "<body><nav>" + String(repeating: "<a href='/x'>menu item</a> ", count: 3) + "</nav><main><p>" + String(repeating: "Real article text. ", count: 20) + "</p></main><footer>Copyright</footer></body>"
        let extract = HTMLText.extract(html, baseURL: base)
        #expect(extract.text.hasPrefix("Real article text."))
        #expect(!extract.text.contains("Copyright"))
    }

    @Test func aScriptOnlyShellNeedsJavaScript() {
        let html = "<html><body><div id='root'></div><noscript>You need to enable JavaScript to run this app.</noscript><script src='a.js'></script></body></html>"
        #expect(HTMLText.extract(html, baseURL: base).needsJavaScript)
    }
}

/// Answers with canned responses and records how the tool asked.
final class FakeTransport: HTTPTransport, Sendable {
    let respond: @Sendable (URL, @Sendable (URL, URL) -> Bool) -> HTTPResponse
    private let requested = Mutex<[URL]>([])

    init(_ respond: @escaping @Sendable (URL, @Sendable (URL, URL) -> Bool) -> HTTPResponse) {
        self.respond = respond
    }

    var urls: [URL] { requested.withLock { $0 } }

    func get(_ url: URL, limit: Int, allowRedirect: @escaping @Sendable (URL, URL) -> Bool) async throws -> HTTPResponse {
        requested.withLock { $0.append(url) }
        return respond(url, allowRedirect)
    }
}

@Suite struct FetchURLToolTests {
    let context = ToolExecutionContext(sessionID: SessionID(), taskID: TaskID(), invocationID: ToolInvocationID(), policy: SessionPolicy(), timeout: .seconds(5), effects: ToolEffects(effects: .externalRetrieval), emitOutput: { _, _ in })

    static func html(_ url: URL, _ body: String, status: Int = 200, type: String = "text/html; charset=utf-8") -> HTTPResponse {
        HTTPResponse(url: url, status: status, headers: ["Content-Type": type], body: Data(body.utf8), truncated: false)
    }

    @Test func effectsAreRetrievalFromTheHostWithAReason() throws {
        let effects = try FetchURLTool().effects(for: .init(url: "example.com/a"))
        #expect(effects.effects == .externalRetrieval)
        #expect(effects.hosts == ["example.com"])
        #expect(effects.reasons.first?.contains("example.com") == true)
    }

    @Test func readsAPageAsText() async throws {
        let transport = FakeTransport { url, _ in Self.html(url, "<title>Hello</title><p>World</p>") }
        let outcome = try await FetchURLTool(transport: transport).execute(.init(url: "https://example.com/"), context: context)
        #expect(outcome.value.title == "Hello")
        #expect(outcome.value.text == "World")
        #expect(outcome.sources.first?.kind == .http && outcome.sources.first?.identity == "https://example.com/")
        #expect(ObservationText.page(outcome.value, limit: 1_000).hasPrefix("Hello\nhttps://example.com/\n\nWorld"))
    }

    @Test func plainTextAndJSONPassThrough() async throws {
        let transport = FakeTransport { url, _ in Self.html(url, "{\"a\": 1}", type: "application/json") }
        let outcome = try await FetchURLTool(transport: transport).execute(.init(url: "https://api.example.com/v1"), context: context)
        #expect(outcome.value.text == "{\"a\": 1}")
    }

    @Test func aRedirectToAnotherSiteIsReportedNotFollowed() async throws {
        let transport = FakeTransport { url, allow in
            let target = URL(string: "https://elsewhere.example.org/landing")!
            #expect(!allow(url, target))
            return HTTPResponse(url: url, status: 302, headers: ["Location": target.absoluteString], body: Data(), truncated: false, refusedRedirect: target)
        }
        await #expect(throws: TaskFailure.self) { try await FetchURLTool(transport: transport).execute(.init(url: "https://example.com/go"), context: context) }
        do {
            _ = try await FetchURLTool(transport: transport).execute(.init(url: "https://example.com/go"), context: context)
        } catch let failure as TaskFailure {
            #expect(failure.details["location"] == "https://elsewhere.example.org/landing")
            #expect(failure.message.contains("needs its own approval"))
        }
    }

    @Test func binaryContentIsRefused() async throws {
        let transport = FakeTransport { url, _ in HTTPResponse(url: url, status: 200, headers: ["Content-Type": "image/png"], body: Data([0x89, 0x50, 0x4E, 0x47, 0]), truncated: false) }
        await #expect(throws: TaskFailure.self) { try await FetchURLTool(transport: transport).execute(.init(url: "https://example.com/a.png"), context: context) }
    }

    @Test func aTruncatedPageWarns() async throws {
        let transport = FakeTransport { url, _ in HTTPResponse(url: url, status: 200, headers: ["Content-Type": "text/plain"], body: Data("abc".utf8), truncated: true) }
        let outcome = try await FetchURLTool(transport: transport).execute(.init(url: "https://example.com/big.txt", maxBytes: 3), context: context)
        #expect(outcome.value.truncated)
        #expect(outcome.warnings.contains { $0.code == "truncated" })
    }

    @Test func declaredCharsetsAreHonored() {
        let latin1 = Data([0x63, 0x61, 0x66, 0xE9])
        #expect(FetchURLTool.decode(latin1, contentType: "text/plain; charset=iso-8859-1") == "café")
    }

    @Test func aSessionApprovalCoversTheSiteForThatToolOnly() {
        let request = PermissionRequest(sessionID: SessionID(), taskID: TaskID(), toolName: "web.fetch", effects: ToolEffects(effects: .externalRetrieval, hosts: ["example.com"]), normalizedArguments: "https://example.com/a", summary: "", allowedLifetimes: GrantLifetime.allCases)
        let grant = PermissionGrant.covering(request, lifetime: .session)
        var sameSite = request
        sameSite.normalizedArguments = "https://example.com/b"
        var otherSite = request
        otherSite.effects = ToolEffects(effects: .externalRetrieval, hosts: ["example.org"])
        var browser = request
        browser.toolName = "web.browser"
        #expect(grant.covers(sameSite))
        #expect(!grant.covers(otherSite))
        #expect(!grant.covers(browser), "opening pages in Safari is its own permission")
        #expect(!PermissionGrant.covering(request, lifetime: .once).covers(sameSite))
    }

    @Test func offlineSessionsNeverFetch() async throws {
        let transport = FakeTransport { url, _ in Self.html(url, "<p>x</p>") }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [ToolHandler(WorkflowKind.fetch, FetchURLTool(transport: transport))], prompter: ScriptedPrompter([.allow(.once)])))
        let input = try JSONValue.encode(FetchURLTool.Arguments(url: "https://example.com/"))
        let result = await dispatcher.run(SessionRequest(text: "fetch", rootKind: WorkflowKind.fetch, input: input, interface: .test), policy: SessionPolicy(offline: true), sink: NullEventSink())
        #expect(result.failures.first?.code == .permissionDenied)
        #expect(transport.urls.isEmpty)
    }
}

@Suite struct WebAgentTests {
    @Test func webAddressesAndWordsBringTheWebTools() {
        #expect(RoutingRules.namesWebAddress("summarize https://example.com/post"))
        #expect(RoutingRules.namesWebAddress("what does www.swift.org say"))
        #expect(!RoutingRules.namesWebAddress("read Package.swift"))
        #expect(ToolGroup.candidates(for: "summarize https://example.com/post", mayChange: false, readOnly: false).contains(.web))
        #expect(!ToolGroup.candidates(for: "summarize https://example.com/post", mayChange: false, readOnly: true).contains(.web), "the quick path never asks for approval")
    }

    @Test func callVettingRejectsAddressesThatCannotBeFetched() {
        let vet = CallVetting(workingDirectory: NSTemporaryDirectory(), allowed: Set(AgentTool.allCases))
        guard case .failure(let local) = vet.vet(ToolCall(tool: .fetchURL, query: "http://localhost:3000")) else { Issue.record("expected rejection"); return }
        #expect(local.reason.contains("does not fetch local addresses"))
        guard case .success = vet.vet(ToolCall(tool: .fetchURL, query: "https://example.com")) else { Issue.record("expected a pass"); return }
        #expect(ToolCall(tool: .openPage, query: "").validated() == nil)
    }

    @Test func safariSetupErrorsSayHowToTurnAutomationOn() {
        let body = Data(#"{"value":{"error":"session not created","message":"Could not create a session: You must enable the 'Allow remote automation' option in Safari's Develop menu to control Safari via WebDriver."}}"#.utf8)
        let failure = WebDriverSession.failure(from: body, status: 500)
        #expect(failure.code == .toolUnavailable)
        #expect(failure.message.contains("safaridriver --enable"))
    }

    @Test func safariRefusesUnderANarrowNetworkScope() async throws {
        var policy = SessionPolicy()
        policy.network = .approvedDomainsOnly(["example.com"])
        let context = ToolExecutionContext(sessionID: SessionID(), taskID: TaskID(), invocationID: ToolInvocationID(), policy: policy, timeout: .seconds(5), effects: ToolEffects(effects: .externalRetrieval), emitOutput: { _, _ in })
        await #expect(throws: TaskFailure.self) { try await BrowserPageTool().execute(.init(url: "https://example.com"), context: context) }
    }
}
