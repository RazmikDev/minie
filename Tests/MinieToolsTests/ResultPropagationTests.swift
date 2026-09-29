import Foundation
import MinieTesting
import Synchronization
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieWorkflows

/// What a worker finds reaches the user, whatever fails later.
@Suite struct ResultPropagationTests {
    func run(_ kind: TaskKind, _ text: String, input: some Encodable, in workspace: Workspace, model: FakeModel) async -> SessionResult {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model))
        let request = SessionRequest(text: text, rootKind: kind, input: (try? JSONValue.encode(input)) ?? .null, interface: .test, workingDirectory: workspace.root)
        return await dispatcher.run(request, policy: SessionPolicy(workspaceRoots: [workspace.root], interactive: false))
    }

    static func answer(_ thought: String) -> JSONValue {
        ["thought": .string(thought), "action": "answer", "calls": []]
    }

    /// A model failure mid-run ends the rounds, not the findings.
    @Test func aFailingRoundKeepsWhatWasFound() async throws {
        let workspace = try Workspace()
        try workspace.write("notes.md", "Launch is on Friday.\n")
        let steps = Counter()
        let model = FakeModel { request in
            switch request.templateID {
            case "agent.step":
                steps.increment() == 1 ? .structured(StepModel.step("read_file", "notes.md")) : .failure(TaskFailure(.timeout, "The local model did not answer.", recovery: .transient))
            case "tools.pick": .structured(["tools": []])
            default: .text(["x"])
            }
        }
        let result = await run(WorkflowKind.worker, "When is the launch?", input: WorkRequest(goal: "When is the launch?"), in: workspace, model: model)
        let report = try #require(result.output?.decoded(WorkReport.self))
        #expect(report.findings.contains { $0.text.contains("Launch is on Friday.") })
        #expect(result.warnings.contains { $0.message.contains("did not answer") })
    }

    /// Each sub-worker's conclusion reaches the parent report, and sub-workers never split again.
    @Test func subWorkerConclusionsReachTheParent() async throws {
        let workspace = try Workspace()
        try workspace.write("A.md", "alpha\n")
        try workspace.write("B.md", "beta\n")
        let model = StepModel([Self.answer("A.md says alpha."), Self.answer("B.md says beta.")], decide: ["calls": [StepModel.call("read_file", "A.md")]],
                              split: ["Read A.md and summarize it", "Read B.md and summarize it"])
        let result = await run(WorkflowKind.worker, "Compare A.md and B.md", input: WorkRequest(goal: "Compare A.md and B.md"), in: workspace, model: model.model)
        let report = try #require(result.output?.decoded(WorkReport.self))
        let texts = report.findings.map(\.text)
        #expect(texts.contains("A.md says alpha.") && texts.contains("B.md says beta."), "\(texts)")
        #expect(model.model.requests.filter { $0.templateID == "worker.split" }.count == 1, "sub-worker goals with \"and\" do not split again")
    }

    /// When the reply cannot be written, the chat shows the report instead of failing the turn.
    @Test func aFailedReplyStillShowsTheReport() async throws {
        let workspace = try Workspace()
        try workspace.write("notes.md", "Launch is on Friday.\n")
        let steps = Counter()
        let model = FakeModel { request in
            switch request.templateID {
            case "think.decide": .structured(["thought": "", "action": "worker", "goal": "Read notes.md", "changes_mac": false])
            case "agent.step": steps.increment() == 1 ? .structured(StepModel.step("read_file", "notes.md")) : .structured(Self.answer("Launch is on Friday."))
            case "tools.pick": .structured(["tools": []])
            case "chat.reply": .failure(TaskFailure(.contextTooLarge, "The request does not fit the model's context window."))
            default: .text(["x"])
            }
        }
        let result = await run(WorkflowKind.chat, "what does notes.md say?", input: ChatHandler.Input(), in: workspace, model: model)
        let reply = try #require(result.output?.decoded(Reply.self)?.reply)
        #expect(reply.contains("This is what was found"))
        #expect(reply.contains("Launch is on Friday."))
        #expect(result.warnings.contains { $0.code == "replyFailed" })
    }

    /// "Sum up the changes" asks about Git changes; it is not a request to change files, even if the model says so.
    @Test func aQuestionAboutChangesIsNotAChangeRequest() async throws {
        let workspace = try Workspace()
        let model = FakeModel { request in
            request.templateID == "think.decide" ? .structured(["thought": "", "action": "worker", "goal": "Summarize the changes in the repository", "changes_mac": true]) : .text(["x"])
        }
        let result = await run(WorkflowKind.think, "sum up the changes in the repo", input: ThinkRequest(), in: workspace, model: model)
        let decision = try #require(result.output?.decoded(Decision.self))
        #expect(decision.kind == .worker)
        #expect(decision.work?.mayChange == false)
    }

    /// The gate writes each place one way, so the same read in two spellings is one call.
    @Test func pathSpellingsAreOneCall() throws {
        let workspace = try Workspace()
        try workspace.write("minie-spec.md", "x\n")
        let vet = CallVetting(workingDirectory: workspace.root, allowed: Set(AgentTool.allCases), roots: [workspace.root])
        let spellings = ["minie-spec.md", "./minie-spec.md", workspace.root + "/minie-spec.md"]
        let paths = spellings.compactMap { try? vet.vet(ToolCall(tool: .readFile, path: $0)).get().path }
        #expect(paths == ["./minie-spec.md", "./minie-spec.md", "./minie-spec.md"])
        var scratchpad = Scratchpad()
        let admitted = spellings.compactMap { try? vet.vet(ToolCall(tool: .readFile, path: $0)).get() }.filter { scratchpad.admit($0) }
        #expect(admitted.count == 1)
    }

    /// Git tools named with a file run in its folder, the repository.
    @Test func gitCallsOnAFileUseItsFolder() throws {
        let workspace = try Workspace()
        try workspace.write("minie-spec.md", "x\n")
        let vet = CallVetting(workingDirectory: workspace.root, allowed: Set(AgentTool.allCases), roots: [workspace.root])
        #expect((try? vet.vet(ToolCall(tool: .gitStatus, path: "./minie-spec.md")).get().path) == ".")
        #expect((try? vet.vet(ToolCall(tool: .readFile, path: "./minie-spec.md")).get().path) == "./minie-spec.md")
        #expect((try? vet.vet(ToolCall(tool: .searchContents, path: "./minie-spec.md", query: "Minie")).get().path) == ".", "searches need a folder")
        #expect((try? vet.vet(ToolCall(tool: .listDirectory, path: "./minie-spec.md")).get().path) == ".")
    }
}
