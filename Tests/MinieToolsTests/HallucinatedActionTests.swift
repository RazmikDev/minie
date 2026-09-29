import Foundation
import MinieTesting
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieWorkflows

/// Regressions from a chat where "Create a new markdown file" was answered "Done." without any tool running, and
/// later turns trusted that claim ("the file is named new_markdown.md").
@Suite struct HallucinatedActionTests {
    func run(_ kind: TaskKind, _ text: String, in workspace: Workspace, model: FakeModel, input: JSONValue = .null) async -> SessionResult {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model))
        let request = SessionRequest(text: text, rootKind: kind, input: input, interface: .test, workingDirectory: workspace.root)
        return await dispatcher.run(request, policy: SessionPolicy(workspaceRoots: [workspace.root], interactive: false))
    }

    func decision(_ result: SessionResult) throws -> Decision {
        guard case .structured(let value)? = result.output else { throw FakeError("no decision") }
        return try value.decode(Decision.self)
    }

    static func verdict(_ action: String, changesMac: Bool = false) -> JSONValue {
        ["needs": "", "known": "", "missing": "", "action": .string(action), "calls": [], "goal": "", "changes_mac": .bool(changesMac)]
    }

    static let workedBefore = try! JSONValue.encode(ThinkRequest(
        history: [ChatTurn(role: .user, text: "Tell me the size of the directory"),
                  ChatTurn(role: .assistant, text: "964 MB.", checked: true, found: "Asked worker: size of .\nStatus: done\nFound:\n- 964 MB in total (.)")]
    ))

    /// The model read a change request but chose to answer: a direct answer cannot make one, so a worker gets it.
    @Test func aChangeRequestIsDelegatedEvenWhenTheModelSaysRespond() async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: Self.verdict("respond", changesMac: true))
        let decided = try decision(await run(WorkflowKind.think, "Create a new markdown file", in: workspace, model: model.model, input: Self.workedBefore))
        #expect(decided.kind == .worker)
        #expect(decided.work?.mayChange == true)
        #expect(decided.reason == "change request")
    }

    @Test func aChangeRequestIsNeverAQuickLookup() async throws {
        let workspace = try Workspace()
        let quick: JSONValue = ["action": "tools", "calls": [["tool": "list_directory", "path": ".", "query": ""]], "goal": "", "changes_mac": true]
        let model = StepModel([], decide: quick)
        let decided = try decision(await run(WorkflowKind.think, "Create a notes folder", in: workspace, model: model.model, input: Self.workedBefore))
        #expect(decided.kind == .worker)
    }

    /// Only the model's reading of the conversation tells that this is a change request.
    @Test func theModelsChangeReadingIsTheChangeIntent() async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: Self.verdict("respond", changesMac: true))
        let decided = try decision(await run(WorkflowKind.think, "I need you add a hello world message there", in: workspace, model: model.model, input: Self.workedBefore))
        #expect(decided.kind == .worker)
        #expect(decided.work?.mayChange == true)
    }

    @Test func aChangeVerbWithoutFileWordingStillAnswersDirectly() async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: Self.verdict("respond"))
        let decided = try decision(await run(WorkflowKind.think, "write a haiku about autumn", in: workspace, model: model.model, input: Self.workedBefore))
        #expect(decided.kind == .respond, "a haiku is not a change on the Mac")
    }

    /// The thinker sees which assistant turns were never checked against the Mac, and is told not to trust them.
    @Test func uncheckedClaimsAreMarkedForTheThinker() async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: Self.verdict("respond"))
        let input = try JSONValue.encode(ThinkRequest(history: [
            ChatTurn(role: .user, text: "Tell me the size of the directory"),
            ChatTurn(role: .assistant, text: "964 MB.", checked: true, found: "Asked worker: size of .\nStatus: done"),
            ChatTurn(role: .user, text: "Create a new markdown file"),
            ChatTurn(role: .assistant, text: "Done."),
        ]))
        _ = await run(WorkflowKind.think, "what is the name of that file?", in: workspace, model: model.model, input: input)
        let request = try #require(model.model.requests.first { $0.templateID == "think.decide" })
        #expect(request.prompt.contains("Assistant: 964 MB."))
        #expect(request.prompt.contains("Assistant (answered without checking the Mac): Done."))
        #expect(request.instructions.contains("is not evidence"))
        #expect(request.instructions.contains("always worker, never respond"))
    }

    @Test func chatSessionRecordsWhichRepliesWereChecked() async throws {
        let workspace = try Workspace()
        try workspace.write("a.txt", "hello\n")
        var session = ChatSession()
        let direct = await run(WorkflowKind.chat, "hi", in: workspace, model: FakeModel(reply: "Hello!"))
        session.record(message: "hi", result: direct)
        let quick: JSONValue = ["action": "tools", "calls": [["tool": "read_file", "path": "a.txt", "query": ""]], "goal": "", "changes_mac": false]
        let worked = await run(WorkflowKind.chat, "what is in a.txt?", in: workspace, model: StepModel([], decide: quick).model, input: try JSONValue.encode(session.input()))
        session.record(message: "what is in a.txt?", result: worked)
        #expect(session.history.filter { $0.role == .assistant }.map(\.checked) == [false, true])
    }

    /// The direct answer is told it did nothing on the Mac, and knows what Minie can do.
    @Test func directAnswersMayNotClaimActions() async throws {
        let workspace = try Workspace()
        let model = FakeModel(reply: "ok")
        _ = await run(WorkflowKind.chat, "hi", in: workspace, model: model)
        let instructions = try #require(model.requests.first { $0.templateID == "respond" }?.instructions)
        #expect(instructions.contains("Never say or imply"))
        #expect(instructions.contains("never say you have"))
    }

    /// Turns saved before `checked` existed still decode, as unchecked.
    @Test func olderTurnsDecodeAsUnchecked() throws {
        let turn = try JSONValue.object(["role": "assistant", "text": "Done."]).decode(ChatTurn.self)
        #expect(turn.checked == false)
    }
}

@Suite struct RefusedChangeTests {
    /// A refused create_file must not be reported as made: the no-change line comes before the conclusion, and
    /// the reply prompt says outright that the requested change did not happen.
    @Test func aRefusedChangeIsReportedAsNotMade() async throws {
        let workspace = try Workspace()
        let decide: JSONValue = ["action": "worker", "calls": [], "goal": "Create notes.md", "changes_mac": true]
        let model = StepModel([StepModel.round(AgentChangeTests.call("create_file", "notes.md", content: "# Notes\n"))], decide: decide)
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model.model))
        let request = SessionRequest(text: "Create a new markdown file", rootKind: WorkflowKind.chat, interface: .test, workingDirectory: workspace.root)
        _ = await dispatcher.run(request, policy: SessionPolicy(workspaceRoots: [workspace.root], interactive: false))
        #expect(!FileManager.default.fileExists(atPath: workspace.root + "/notes.md"))
        let reply = try #require(model.model.requests.last { $0.templateID == "chat.reply" }?.prompt)
        #expect(reply.contains("Status: partly done\nNothing was changed on the Mac."))
        #expect(reply.contains("was NOT made"))
        #expect(reply.contains("give this one, not the conclusion"), "the refusal is the reason given")
        #expect(reply.contains("\nUser's message: Create a new markdown file"))
    }

    @Test func aMadeChangeIsNotFlaggedAsMissing() {
        let prompt = Prompts.chatReply("create it", history: [], memory: [], task: WorkRequest(goal: "g", mayChange: true), report: "Status: done", environment: [], missingChange: nil).prompt
        #expect(!prompt.contains("NOT made"))
        #expect(prompt.hasSuffix("tags.\nUser's message: create it"))
    }
}
