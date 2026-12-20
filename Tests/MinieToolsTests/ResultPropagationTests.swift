import Foundation
import MinieTesting
import Synchronization
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieActors

/// What a worker finds reaches the user, whatever fails later.
@Suite struct ResultPropagationTests {
    func run(_ kind: TaskKind, _ text: String, input: some Encodable, in workspace: Workspace, model: FakeModel) async -> SessionResult {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Actors.handlers(), model: model))
        let request = SessionRequest(text: text, rootKind: kind, input: (try? JSONValue.encode(input)) ?? .null, interface: .test, workingDirectory: workspace.root)
        return await dispatcher.run(request, policy: SessionPolicy(workspaceRoots: [workspace.root], interactive: false))
    }

    static func answer(_ thought: String) -> JSONValue {
        ["thought": .string(thought), "action": "answer", "calls": []]
    }

    @Test func plainListingPreservesRealNamesWhileFilteredQuestionsStillUseTheModel() async throws {
        let workspace = try Workspace()
        try workspace.write("flight notes.txt", "sample")
        let model = FakeModel { request in
            switch request.templateID {
            case "think.decide": .structured(["action": "tools", "goal": "Inspect the directory"])
            case "think.calls": .structured(["calls": [StepModel.call("list_directory", ".")]])
            case "chat.reply": .text(["A summarized answer"])
            default: .text(["unexpected"])
            }
        }
        let plain = await run(ActorKind.chat, "List the files in this folder.", input: ChatRequest(), in: workspace, model: model)
        let reply = try #require(plain.output?.decoded(Reply.self))
        #expect(reply.reply.split(separator: "\n").last == "flight notes.txt")
        #expect(reply.report?.directoryListing == reply.reply)
        #expect(!model.requests.contains { $0.templateID == "chat.reply" })

        let filtered = await run(ActorKind.chat, "List the files in this folder that are empty.", input: ChatRequest(), in: workspace, model: model)
        #expect(try filtered.output?.decoded(Reply.self)?.reply == "A summarized answer")
    }

    @Test(arguments: [false, true]) func workerCanRequestTheDirectoryItSawDuringOrientation(repeats: Bool) async throws {
        let workspace = try Workspace()
        try workspace.write("roster.txt", "sample")
        let steps = Counter()
        let model = FakeModel { request in
            switch request.templateID {
            case "think.decide": .structured(["action": "worker", "goal": "List the current folder"])
            case "tools.select": .structured(["tools": ["list_directory"]])
            case "worker.step": steps.increment() == 1 || repeats ? .structured(StepModel.step("list_directory", ".")) : .structured(Self.answer("Done."))
            default: .text(["unexpected"])
            }
        }
        let result = await run(ActorKind.chat, "Show the files here", input: ChatRequest(), in: workspace, model: model)
        let reply = try #require(result.output?.decoded(Reply.self))
        #expect(reply.reply.split(separator: "\n").last == "roster.txt")
        #expect(reply.report?.problems.isEmpty == !repeats)
        #expect(model.requests.filter { $0.templateID == "worker.step" }.count == 2)
    }

    @Test func failedFirstStepReportsItsErrorWithoutGeneratingAnotherReply() async throws {
        let workspace = try Workspace()
        try workspace.write("unrelated.txt", "background")
        let problem = "The model could not finish generating a tool call."
        let model = FakeModel { request in
            switch request.templateID {
            case "think.decide": .structured(["action": "worker", "goal": "Check this folder"])
            case "tools.select": .structured(["tools": []])
            case "worker.step": .failure(TaskFailure(.invalidStructuredOutput, problem))
            default: .text(["<data>"])
            }
        }
        let result = await run(ActorKind.chat, "Check this folder", input: ChatRequest(), in: workspace, model: model)
        let reply = try #require(result.output?.decoded(Reply.self))
        #expect(reply.reply == problem)
        #expect(result.status == .partial && reply.report?.status == .failed)
        #expect(!model.requests.contains { $0.templateID == "chat.reply" })
    }

    /// A model failure mid-run ends the rounds, not the findings.
    @Test func aFailingRoundKeepsWhatWasFound() async throws {
        let workspace = try Workspace()
        try workspace.write("notes.md", "Launch is on Friday.\n")
        let steps = Counter()
        let model = FakeModel { request in
            switch request.templateID {
            case "worker.step":
                steps.increment() == 1 ? .structured(StepModel.step("read_file", "notes.md")) : .failure(TaskFailure(.timeout, "The local model did not answer.", recovery: .transient))
            case "tools.select": .structured(["tools": []])
            default: .text(["x"])
            }
        }
        let result = await run(ActorKind.worker, "When is the launch?", input: WorkRequest(goal: "When is the launch?"), in: workspace, model: model)
        let report = try #require(result.output?.decoded(WorkReport.self))
        #expect(report.findings.contains { $0.text.contains("Launch is on Friday.") })
        #expect(result.warnings.contains { $0.message.contains("did not answer") })
    }

    /// Each sub-worker's conclusion reaches the parent report, and sub-workers are never offered a split again.
    @Test func subWorkerConclusionsReachTheParent() async throws {
        let workspace = try Workspace()
        try workspace.write("A.md", "alpha\n")
        try workspace.write("B.md", "beta\n")
        let split: JSONValue = ["thought": "Two parts.", "action": "split", "calls": [], "subtasks": ["Read A.md and summarize it", "Read B.md and summarize it"]]
        let model = StepModel([split, Self.answer("A.md says alpha."), Self.answer("B.md says beta.")], decide: ["calls": [StepModel.call("read_file", "A.md")]])
        let result = await run(ActorKind.worker, "Compare A.md and B.md", input: WorkRequest(goal: "Compare A.md and B.md"), in: workspace, model: model.model)
        let report = try #require(result.output?.decoded(WorkReport.self))
        let texts = report.findings.map(\.text)
        #expect(texts.contains("A.md says alpha.") && texts.contains("B.md says beta."), "\(texts)")
        let subSteps = model.model.requests.filter { $0.templateID == "worker.step" && $0.prompt.contains("W part of:") }
        #expect(subSteps.count == 2 && !subSteps.contains { $0.prompt.contains("choose split") }, "sub-workers are never offered a split")
    }

    /// When the reply cannot be written, the chat shows the report instead of failing the turn.
    @Test func aFailedReplyStillShowsTheReport() async throws {
        let workspace = try Workspace()
        try workspace.write("notes.md", "Launch is on Friday.\n")
        let steps = Counter()
        let model = FakeModel { request in
            switch request.templateID {
            case "think.decide": .structured(["action": "worker", "goal": "Read notes.md", "changes_mac": false])
            case "worker.step": steps.increment() == 1 ? .structured(StepModel.step("read_file", "notes.md")) : .structured(Self.answer("Launch is on Friday."))
            case "tools.select": .structured(["tools": []])
            case "chat.reply": .failure(TaskFailure(.contextTooLarge, "The request does not fit the model's context window."))
            default: .text(["x"])
            }
        }
        let result = await run(ActorKind.chat, "what does notes.md say?", input: ChatRequest(), in: workspace, model: model)
        let reply = try #require(result.output?.decoded(Reply.self)?.reply)
        #expect(reply.contains("This is what was found"))
        #expect(reply.contains("Launch is on Friday."))
        #expect(result.warnings.contains { $0.code == "replyFailed" })
    }

    /// "Sum up the changes" asks about Git changes. Whether that is a request to change files is the model's reading
    /// (the schema tells it that changes that already happened are not), and the worker gets it as is.
    @Test func theModelsReadingOfChangeIntentReachesTheWorker() async throws {
        let workspace = try Workspace()
        let model = FakeModel { request in
            request.templateID == "think.decide" ? .structured(["action": "worker", "goal": "Summarize the changes in the repository", "changes_mac": false]) : .text(["x"])
        }
        let result = await run(ActorKind.thinker, "sum up the changes in the repo", input: ThinkRequest(), in: workspace, model: model)
        let decision = try #require(result.output?.decoded(Decision.self))
        #expect(decision.kind == .worker)
        #expect(decision.work?.mayChange == false)
    }

    /// The gate writes each place one way, so the same read in two spellings is one call.
    @Test func pathSpellingsAreOneCall() throws {
        let workspace = try Workspace()
        try workspace.write("minie-spec.md", "x\n")
        let vet = CallVetting(workingDirectory: workspace.root, allowed: Set(ActorTool.allCases), roots: [workspace.root])
        let spellings = ["minie-spec.md", "./minie-spec.md", workspace.root + "/minie-spec.md"]
        let paths = spellings.compactMap { try? vet.vet(ToolCall(tool: .readFile, path: $0)).get().path }
        #expect(paths == ["./minie-spec.md", "./minie-spec.md", "./minie-spec.md"])
        var scratchpad = Scratchpad()
        let admitted = spellings.compactMap { try? vet.vet(ToolCall(tool: .readFile, path: $0)).get() }.filter { scratchpad.admit($0) }
        #expect(admitted.count == 1)
    }

    /// Commands named with a file run in its folder (Git in the repository).
    @Test func commandsOnAFileRunInItsFolder() throws {
        let workspace = try Workspace()
        try workspace.write("minie-spec.md", "x\n")
        let vet = CallVetting(workingDirectory: workspace.root, allowed: Set(ActorTool.allCases), roots: [workspace.root])
        #expect((try? vet.vet(ToolCall(tool: .runCommand, path: "./minie-spec.md", command: ["git", "status"])).get().path) == ".")
        #expect((try? vet.vet(ToolCall(tool: .readFile, path: "./minie-spec.md")).get().path) == "./minie-spec.md")
        #expect((try? vet.vet(ToolCall(tool: .searchContents, path: "./minie-spec.md", query: "Minie")).get().path) == ".", "searches need a folder")
        #expect((try? vet.vet(ToolCall(tool: .listDirectory, path: "./minie-spec.md")).get().path) == ".")
    }
}
