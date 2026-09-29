import Foundation
import MinieTesting
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieWorkflows

/// `list_tools` lists what is declared: every tool the model can call, in the family the tool declares, with the
/// status its own implementations and the session's settings give it. No list is kept by hand.
@Suite struct ToolCatalogTests {
    let interactive = SessionPolicy(interactive: true)

    /// The catalog with implementations named in `missing` reporting themselves unavailable.
    func catalog(_ policy: SessionPolicy, sandbox: Bool = true, missing: Set<String> = []) async -> ToolCatalog {
        await ToolCatalog.current(policy: policy, sandbox: sandbox) { tool in
            missing.contains(tool.descriptor.name) ? .unavailable(reason: "\(tool.descriptor.name) is missing") : .available
        }
    }

    func entry(_ tool: AgentTool, in catalog: ToolCatalog) throws -> ToolCatalog.Entry {
        try #require(catalog.families.flatMap(\.tools).first { $0.name == tool.rawValue })
    }

    /// A tool is listed because it is declared: each appears once, in its own family, and in what the model reads.
    @Test func everyDeclaredToolIsListedOnceInItsFamily() async throws {
        let catalog = await catalog(interactive)
        let listed = catalog.families.flatMap { family in family.tools.map { (family: family.name, tool: $0.name) } }
        #expect(listed.map(\.tool).sorted() == AgentTool.allCases.map(\.rawValue).sorted())
        for (family, tool) in listed {
            #expect(AgentTool(rawValue: tool)?.family.rawValue == family, "\(tool) is listed in the family it declares")
            #expect(catalog.text.contains(tool))
        }
        #expect(ToolGroup.allCases.flatMap(\.tools).count == AgentTool.allCases.count, "families are derived, so none is missed or doubled")
    }

    @Test func statusesFollowTheSessionsSettings() async throws {
        let open = await catalog(interactive)
        #expect(try entry(.readFile, in: open).availability == .available)
        #expect(try entry(.currentTime, in: open).detail == "runs at once")
        #expect(try entry(.fetchURL, in: open).availability == .approval)
        #expect(try entry(.createFile, in: open).availability == .approval)
        #expect(try entry(.runCommand, in: open).availability == .approval)

        let locked = await catalog(SessionPolicy(offline: true, readOnly: true, interactive: true))
        #expect(try entry(.fetchURL, in: locked).availability == .blocked)
        #expect(try entry(.fetchURL, in: locked).detail == "--offline forbids network access")
        #expect(try entry(.appendText, in: locked).detail == "--read-only forbids changes")
        #expect(try entry(.runCommand, in: locked).availability == .limited)
        #expect(try entry(.runCommand, in: locked).detail.hasSuffix("others are blocked by --offline and --read-only"))

        let unattended = await catalog(SessionPolicy(interactive: false))
        #expect(try entry(.moveItem, in: unattended).availability == .blocked)
        #expect(try entry(.fetchURL, in: unattended).availability == .blocked)
        #expect(try entry(.listDirectory, in: unattended).availability == .available)

        let unsandboxed = await catalog(interactive, sandbox: false)
        #expect(try entry(.runCommand, in: unsandboxed).detail == "every program after the user approves it (sandbox-exec is missing)")
    }

    /// Availability is the implementation's own: a missing Safari driver blocks open_page, not fetch_url.
    @Test func aToolsOwnAvailabilityDecides() async throws {
        let catalog = await catalog(interactive, missing: [BrowserPageTool().descriptor.name])
        #expect(try entry(.openPage, in: catalog).availability == .blocked)
        #expect(try entry(.openPage, in: catalog).detail == "web.browser is missing")
        #expect(try entry(.fetchURL, in: catalog).availability == .approval)
        let web = try #require(catalog.families.first { $0.name == "web" })
        #expect(web.groups.map(\.tools) == [["fetch_url"], ["open_page"]], "tools that run differently are listed apart")
        #expect(catalog.text.contains("  open_page: not available; web.browser is missing."))
    }

    /// The chat's own description of its tools is made from the families' declarations, never kept by hand.
    @Test func theChatNamesEveryDeclaredFamily() {
        for family in ToolGroup.allCases {
            #expect(Prompts.assistantInstructions.contains("\(family.rawValue) (\(family.summary))"))
        }
    }

    /// The meta-tool is one of the thinker's lookups; the worker's prompt already lists its own tools.
    @Test func listToolsIsALookupNotAWorkerTool() {
        #expect(AgentTool.lookupTools.contains(.listTools))
        #expect(!AgentTool.workerTools.contains(.listTools))
        #expect(!AgentTool.offered(for: WorkRequest(goal: "g", mayChange: true)).contains(.listTools))
    }

    /// "What can you do?" end to end: the thinker's lookup calls list_tools, and the reply is written from the
    /// session's catalog, not from a fixed description.
    @Test func theChatAnswersWhatItCanDoFromTheCatalog() async throws {
        let workspace = try Workspace()
        let verdict: JSONValue = ["needs": "", "known": "", "missing": "", "changes_mac": false, "action": "tools", "goal": "List Minie's tools and what each can do in this session",
                                  "think_more": false, "calls": [StepModel.call("list_tools")]]
        let model = StepModel([], decide: verdict)
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model.model))
        let request = SessionRequest(text: "what can you do?", rootKind: WorkflowKind.chat, interface: .test, workingDirectory: workspace.root)
        let result = await dispatcher.run(request, policy: SessionPolicy(offline: true, workspaceRoots: [workspace.root], interactive: false))
        #expect(result.status == .completed)
        let templates = model.model.requests.map(\.templateID)
        #expect(templates == ["think.decide", "think.calls", "chat.reply"], "\(templates)")
        let calls = try #require(model.model.requests.first { $0.templateID == "think.calls" })
        #expect(calls.prompt.contains("list_tools()"), "the lookup is offered the meta-tool")
        let reply = try #require(model.model.requests.last?.prompt)
        #expect(reply.contains("Minie's tools in this session"))
        #expect(reply.contains("--offline forbids network access"), "the session's own settings reach the reply")
    }
}
