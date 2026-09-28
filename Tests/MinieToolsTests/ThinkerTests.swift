import Foundation
import MinieTesting
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieWorkflows

/// The thinker decides; the chat agent converses; the headless root shows the worker's report as is.
@Suite struct ThinkerTests {
    func run(_ kind: TaskKind, _ text: String, in workspace: Workspace, model: FakeModel, input: JSONValue = .null) async -> SessionResult {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model))
        let request = SessionRequest(text: text, rootKind: kind, input: input, interface: .test, workingDirectory: workspace.root)
        return await dispatcher.run(request, policy: SessionPolicy(workspaceRoots: [workspace.root], interactive: false))
    }

    func decision(_ result: SessionResult) throws -> Decision {
        guard case .structured(let value)? = result.output else { throw FakeError("no decision") }
        return try value.decode(Decision.self)
    }

    @Test func plainMessagesNeedNoToolsAndNoModel() async throws {
        let workspace = try Workspace()
        let model = StepModel([])
        let result = await run(WorkflowKind.think, "write a haiku about autumn", in: workspace, model: model.model)
        let decided = try decision(result)
        #expect(decided.kind == .respond)
        #expect(decided.work == nil)
        #expect(model.model.requests.isEmpty, "a deterministic decision costs no generation")
    }

    @Test func fileWordingBecomesAWorkRequest() async throws {
        let workspace = try Workspace()
        let model = StepModel([])
        let result = await run(WorkflowKind.think, "Can you rename a.txt to b.txt?", in: workspace, model: model.model)
        let decided = try decision(result)
        #expect(decided.kind == .worker)
        let work = try #require(decided.work)
        #expect(work.goal == "Can you rename a.txt to b.txt?")
        #expect(work.mayChange && !work.requireMatches)
        #expect(model.model.requests.map(\.templateID) == ["think.decide"], "a worker task costs the thinker one decision; the worker selects its own tools")
    }

    @Test func weakHintsAskTheModelOnce() async throws {
        let workspace = try Workspace()
        let model = StepModel([], needsFiles: false)
        let result = await run(WorkflowKind.think, "which class handles retries?", in: workspace, model: model.model)
        #expect(try decision(result).kind == .respond)
        #expect(model.model.requests.map(\.templateID) == ["think.decide"])
    }

    /// After work was done, a follow-up without file wording still reaches the model, which sees the conversation
    /// and the earlier results; an acknowledgement does not.
    @Test func followUpsAfterWorkAreDecidedByTheModel() async throws {
        let workspace = try Workspace()
        try FileManager.default.createDirectory(atPath: workspace.root + "/Sources", withIntermediateDirectories: true)
        let history = [ChatTurn(role: .user, text: "What's the size of the directory?"), ChatTurn(role: .assistant, text: "It has 5 items.")]
        let memory = ["Asked worker: size of the directory\nStatus: done\nFound:\n- 5 items (.)"]
        let quick: JSONValue = ["thought": "Byte sizes need file_info.", "action": "tools", "calls": [["tool": "file_info", "path": "./Sources", "query": ""]], "goal": ""]
        let model = StepModel([], decide: quick)
        let input = try JSONValue.encode(ThinkRequest(history: history, memory: memory))
        let decided = try decision(await run(WorkflowKind.think, "Not the count, but size", in: workspace, model: model.model, input: input))
        #expect(decided.kind == .tools)
        #expect(decided.calls == [ToolCall(tool: .fileInfo, path: "./Sources")])
        let prompt = try #require(model.model.requests.first?.prompt)
        #expect(prompt.contains("User: What's the size of the directory?") && prompt.contains("- 5 items (.)"))

        let thanks = StepModel([], decide: quick)
        #expect(try decision(await run(WorkflowKind.think, "thanks, got it", in: workspace, model: thanks.model, input: input)).kind == .respond)
        #expect(thanks.model.requests.isEmpty)
    }

    /// The tools path end to end: the thinker selects the tool and writes the call, the chat runs it and answers
    /// from its result. No worker is involved.
    @Test func quickLookupRunsTheChosenCallsWithoutReasoningRounds() async throws {
        let workspace = try Workspace()
        try workspace.write("Package.swift", "// swift-tools-version: 6.0\nlet package = Package(name: \"Demo\")\n")
        let quick: JSONValue = ["thought": "Read the manifest.", "action": "tools", "calls": [["tool": "read_file", "path": "Package.swift", "query": ""]], "goal": ""]
        let model = StepModel([], decide: quick)
        let result = await run(WorkflowKind.chat, "what does Package.swift declare?", in: workspace, model: model.model)
        #expect(result.status == .completed)
        let templates = model.model.requests.map(\.templateID)
        #expect(templates == ["think.decide", "tools.pick", "think.calls", "chat.reply"], "decision, one group pick, the calls, the reply; one tool needs no review: \(templates)")
        #expect(!templates.contains("agent.step"), "the chat ran the lookup itself; no worker")
        let reply = try #require(model.model.requests.last?.prompt)
        #expect(reply.contains("Package(name: \"Demo\")"))
    }

    @Test func quickLookupsNeverChangeAnything() async throws {
        let workspace = try Workspace()
        let quick: JSONValue = ["thought": "", "action": "tools", "calls": [["tool": "create_file", "path": "x.txt", "query": ""]], "goal": ""]
        let model = StepModel([], decide: quick)
        let decided = try decision(await run(WorkflowKind.think, "Create x.txt in this folder", in: workspace, model: model.model))
        #expect(decided.kind == .worker, "a request for changes goes to the worker even if the model said quick")
    }

    @Test func identifiersRouteWithAMatchRequirement() async throws {
        let workspace = try Workspace()
        let result = await run(WorkflowKind.think, "What is SwiftUI?", in: workspace, model: StepModel([]).model)
        let decided = try decision(result)
        #expect(decided.kind == .worker)
        #expect(decided.work?.requireMatches == true)
    }

    /// Headless is a one-turn chat: chat → thinker → worker, and the chat replies from the worker's report.
    @Test func headlessRequestsGoChatThinkerWorker() async throws {
        let workspace = try Workspace()
        try workspace.write("Package.swift", "// swift-tools-version: 6.0\nlet package = Package(name: \"Demo\")\n")
        let model = StepModel([
            StepModel.round(StepModel.call("read_file", "Package.swift")),
            ["thought": "The package is named Demo.", "action": "answer", "calls": []],
        ])
        let result = await run(WorkflowKind.chat, "what does Package.swift declare?", in: workspace, model: model.model)
        #expect(result.status == .completed)
        let templates = model.model.requests.map(\.templateID)
        #expect(templates.first == "think.decide" && templates.last == "chat.reply", "\(templates)")
        #expect(templates.contains("agent.step"))
        let reply = try #require(model.model.requests.last?.prompt)
        #expect(reply.contains("Conclusion: The package is named Demo."))
        #expect(result.taskCount >= 3, "chat, thinker and worker are separate tasks")
    }

    @Test func headlessAnswersDirectlyWhenNothingNeedsTools() async throws {
        let workspace = try Workspace()
        let model = FakeModel(reply: "Autumn leaves fall.")
        let result = await run(WorkflowKind.chat, "write a haiku about autumn", in: workspace, model: model)
        #expect(EventRendererLike.reply(result) == "Autumn leaves fall.")
        #expect(model.requests.map(\.templateID) == ["respond"])
    }

    @Test func chatSessionFoldsTurnsInAndStaysBounded() async throws {
        let workspace = try Workspace()
        let model = FakeModel(reply: "ok")
        var session = ChatSession(maxTurns: 4)
        for index in 1 ... 3 {
            let result = await run(WorkflowKind.chat, "hello \(index)", in: workspace, model: model, input: try JSONValue.encode(session.input()))
            #expect(session.record(message: "hello \(index)", result: result) == "ok")
        }
        #expect(session.history.count == 4, "two turns of two entries each are kept")
        #expect(session.history.first?.text == "hello 2")
        // The last chat turn saw the earlier exchange.
        #expect(model.requests.last?.prompt.contains("User: hello 2") == true)
        session.reset()
        #expect(session.isEmpty)
    }
}

/// Reads the reply the CLI would print.
enum EventRendererLike {
    static func reply(_ result: SessionResult) -> String? {
        result.output?.decoded(Reply.self)?.reply
    }
}
