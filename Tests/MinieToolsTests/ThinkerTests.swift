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
        #expect(decided.kind == .act)
        let work = try #require(decided.work)
        #expect(work.goal == "Can you rename a.txt to b.txt?")
        #expect(work.mayChange && !work.requireMatches)
        #expect(model.model.requests.isEmpty)
    }

    @Test func weakHintsAskTheModelOnce() async throws {
        let workspace = try Workspace()
        let model = StepModel([], needsFiles: false)
        let result = await run(WorkflowKind.think, "which class handles retries?", in: workspace, model: model.model)
        #expect(try decision(result).kind == .respond)
        #expect(model.model.requests.map(\.templateID) == ["think.route"])
    }

    @Test func identifiersRouteWithAMatchRequirement() async throws {
        let workspace = try Workspace()
        let result = await run(WorkflowKind.think, "What is SwiftUI?", in: workspace, model: StepModel([]).model)
        let decided = try decision(result)
        #expect(decided.kind == .act)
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
        #expect(templates.allSatisfy { $0 == "agent.step" }, "no chat.reply or respond generation: \(templates)")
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
