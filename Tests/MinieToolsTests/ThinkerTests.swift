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
        #expect(decided.kind == .delegate)
        let work = try #require(decided.work)
        #expect(work.goal == "Can you rename a.txt to b.txt?")
        #expect(work.mayChange && !work.requireMatches)
        #expect(model.model.requests.map(\.templateID) == ["think.decide"], "file wording costs one decision")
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
        let history = [ChatTurn(role: .user, text: "What's the size of the directory?"), ChatTurn(role: .assistant, text: "It has 5 items.")]
        let memory = ["Asked worker: size of the directory\nStatus: done\nFound:\n- 5 items (.)"]
        let quick: JSONValue = ["thought": "Byte sizes need file_info.", "action": "quick", "calls": [["tool": "file_info", "path": "./Sources", "query": ""]], "goal": ""]
        let model = StepModel([], decide: quick)
        let input = try JSONValue.encode(ThinkRequest(history: history, memory: memory))
        let decided = try decision(await run(WorkflowKind.think, "Not the count, but size", in: workspace, model: model.model, input: input))
        #expect(decided.kind == .quick)
        #expect(decided.work?.calls == [ToolCall(tool: "file_info", path: "./Sources", query: "")])
        let prompt = try #require(model.model.requests.first?.prompt)
        #expect(prompt.contains("User: What's the size of the directory?") && prompt.contains("- 5 items (.)"))

        let thanks = StepModel([], decide: quick)
        #expect(try decision(await run(WorkflowKind.think, "thanks, got it", in: workspace, model: thanks.model, input: input)).kind == .respond)
        #expect(thanks.model.requests.isEmpty)
    }

    /// Quick path end to end: the worker runs the chosen calls once, no reasoning rounds, and the chat agent
    /// answers from the results.
    @Test func quickLookupRunsTheChosenCallsWithoutReasoningRounds() async throws {
        let workspace = try Workspace()
        try workspace.write("Package.swift", "// swift-tools-version: 6.0\nlet package = Package(name: \"Demo\")\n")
        let quick: JSONValue = ["thought": "Read the manifest.", "action": "quick", "calls": [["tool": "read_file", "path": "Package.swift", "query": ""]], "goal": ""]
        let model = StepModel([], decide: quick)
        let result = await run(WorkflowKind.chat, "what does Package.swift declare?", in: workspace, model: model.model)
        #expect(result.status == .completed)
        let templates = model.model.requests.map(\.templateID)
        #expect(templates == ["think.decide", "chat.reply"], "one decision, one reply: \(templates)")
        let reply = try #require(model.model.requests.last?.prompt)
        #expect(reply.contains("Package(name: \"Demo\")"))
    }

    @Test func quickLookupsNeverChangeAnything() async throws {
        let workspace = try Workspace()
        let quick: JSONValue = ["thought": "", "action": "quick", "calls": [["tool": "create_file", "path": "x.txt", "query": ""]], "goal": ""]
        let model = StepModel([], decide: quick)
        let decided = try decision(await run(WorkflowKind.think, "Create x.txt in this folder", in: workspace, model: model.model))
        #expect(decided.kind == .delegate, "a request for changes goes to the worker even if the model said quick")
    }

    @Test func identifiersRouteWithAMatchRequirement() async throws {
        let workspace = try Workspace()
        let result = await run(WorkflowKind.think, "What is SwiftUI?", in: workspace, model: StepModel([]).model)
        let decided = try decision(result)
        #expect(decided.kind == .delegate)
        #expect(decided.work?.requireMatches == true)
    }

    /// Headless: the thinker routes, the worker works, and the report is the answer. No chat generation runs.
    @Test func headlessRespondShowsTheReportWithoutAChatAgent() async throws {
        let workspace = try Workspace()
        try workspace.write("Package.swift", "// swift-tools-version: 6.0\nlet package = Package(name: \"Demo\")\n")
        let model = StepModel([
            StepModel.round(StepModel.call("read_file", "Package.swift")),
            ["thought": "The package is named Demo.", "action": "answer", "calls": []],
        ])
        let result = await run(WorkflowKind.respond, "what does Package.swift declare?", in: workspace, model: model.model)
        #expect(result.status == .completed)
        let reply = try #require(EventRendererLike.reply(result))
        #expect(reply.hasPrefix("The package is named Demo."))
        #expect(reply.contains("Found"))
        let templates = model.model.requests.map(\.templateID)
        #expect(!templates.contains("chat.reply") && !templates.contains("respond"), "no chat generation in headless mode: \(templates)")
        #expect(result.taskCount >= 3, "root, thinker and worker are separate tasks")
    }

    @Test func headlessAnswersDirectlyWhenNothingNeedsTools() async throws {
        let workspace = try Workspace()
        let model = FakeModel(reply: "Autumn leaves fall.")
        let result = await run(WorkflowKind.respond, "write a haiku about autumn", in: workspace, model: model)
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
        if case .structured(let json)? = result.output { return json["reply"]?.stringValue }
        return nil
    }
}
