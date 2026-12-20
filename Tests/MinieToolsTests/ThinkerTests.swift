import Foundation
import MinieTesting
import Synchronization
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieActors

/// The thinker decides; the chat converses; every message takes the same path.
@Suite struct ThinkerTests {
    func run(_ kind: TaskKind, _ text: String, in workspace: Workspace, model: FakeModel, input: JSONValue = .null, budget: ExecutionBudget = .standard) async -> SessionResult {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Actors.handlers(), model: model))
        let request = SessionRequest(text: text, rootKind: kind, input: input, interface: .test, workingDirectory: workspace.root)
        return await dispatcher.run(request, policy: SessionPolicy(budget: budget, workspaceRoots: [workspace.root], interactive: false))
    }

    func decision(_ result: SessionResult) throws -> Decision {
        guard case .structured(let value)? = result.output else { throw FakeError("no decision") }
        return try value.decode(Decision.self)
    }

    static func verdict(_ action: String, goal: String = "", changesMac: Bool = false, thinkMore: Bool = false, needs: String = "", calls: [JSONValue] = []) -> JSONValue {
        ["needs": .string(needs), "known": "", "missing": "", "changes_mac": .bool(changesMac), "action": .string(action), "goal": .string(goal),
         "think_more": .bool(thinkMore), "calls": .array(calls)]
    }

    /// No wording rule settles a message: a haiku, a greeting and a file question all cost the same one pass.
    @Test func everyMessageIsDecidedByTheModel() async throws {
        let workspace = try Workspace()
        for message in ["write a haiku about autumn", "hi", "what does Package.swift declare?"] {
            let model = StepModel([], needsFiles: false)
            let decided = try decision(await run(ActorKind.thinker, message, in: workspace, model: model.model))
            #expect(decided.kind == .respond && decided.work == nil)
            #expect(model.model.requests.map(\.templateID) == ["think.decide"], "\(message): one sure pass, nothing else")
        }
    }

    @Test(arguments: [
        ("Can you rename a.txt to b.txt?", "think.file"),
        ("Organize this folder by date", "think.decide")
    ])
    func aWorkerTaskCostsTheThinkerItsDecisionOnly(message: String, prompt: String) async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: Self.verdict("worker", changesMac: true))
        let decided = try decision(await run(ActorKind.thinker, message, in: workspace, model: model.model))
        #expect(decided.kind == .worker)
        let work = try #require(decided.work)
        #expect(work.goal == message, "without a written goal the message itself is the task")
        #expect(work.mayChange, "the model's reading of change intent is what the worker gets")
        #expect(model.model.requests.map(\.templateID) == [prompt])
    }

    @Test func unresolvedFileIntentNeedsTheFullDecisionBeforeAction() async throws {
        let workspace = try Workspace()
        let model = StepModel([], needsFiles: false)
        let decided = try decision(await run(ActorKind.thinker, "Rename a.txt to b.txt", in: workspace, model: model.model))
        #expect(decided.kind == .respond && decided.work == nil)
        #expect(model.model.requests.map(\.templateID) == ["think.file", "think.decide"])
    }

    /// After work was done, a follow-up without file wording reaches the model with the conversation and the earlier
    /// results; so does an acknowledgement, which the model answers directly.
    @Test func followUpsAfterWorkAreDecidedByTheModel() async throws {
        let workspace = try Workspace()
        try FileManager.default.createDirectory(atPath: workspace.root + "/Sources", withIntermediateDirectories: true)
        let history = [ChatTurn(role: .user, text: "What's the size of the directory?"),
                       ChatTurn(role: .assistant, text: "It has 5 items.", checked: true, found: "Asked worker: size of the directory\nStatus: done\nFound:\n- 5 items (.)")]
        let quick = Self.verdict("tools", calls: [["tool": "file_info", "path": "./Sources", "query": ""]])
        let model = StepModel([], decide: quick)
        let input = try JSONValue.encode(ThinkRequest(history: history))
        let decided = try decision(await run(ActorKind.thinker, "Not the count, but size", in: workspace, model: model.model, input: input))
        #expect(decided.kind == .tools)
        #expect(decided.calls == [ToolCall(tool: .fileInfo, path: "./Sources")])
        let prompt = try #require(model.model.requests.first?.prompt)
        #expect(prompt.contains("User: What's the size of the directory?") && prompt.contains("- 5 items (.)"))

        let thanks = StepModel([], decide: Self.verdict("respond"))
        #expect(try decision(await run(ActorKind.thinker, "thanks, got it", in: workspace, model: thanks.model, input: input)).kind == .respond)
        #expect(thanks.model.requests.map(\.templateID) == ["think.decide"])
    }

    /// The tools path end to end: the thinker writes the calls in one generation over the lookup tools, the chat runs
    /// them and answers from the result. No selector, no review, no worker.
    @Test func quickLookupRunsTheChosenCallsWithoutReasoningRounds() async throws {
        let workspace = try Workspace()
        try workspace.write("Package.swift", "// swift-tools-version: 6.0\nlet package = Package(name: \"Demo\")\n")
        let quick = Self.verdict("tools", calls: [["tool": "read_file", "path": "Package.swift", "query": ""]])
        let model = StepModel([], decide: quick)
        let result = await run(ActorKind.chat, "what does Package.swift declare?", in: workspace, model: model.model)
        #expect(result.status == .completed)
        let templates = model.model.requests.map(\.templateID)
        #expect(templates == ["think.decide", "think.calls", "chat.reply"], "one pass, the calls, the reply: \(templates)")
        let calls = try #require(model.model.requests.first { $0.templateID == "think.calls" })
        #expect(calls.prompt.contains("run_command(path, command)") && calls.prompt.contains("read_file(path, query)"), "every lookup tool is offered")
        let reply = try #require(model.model.requests.last?.prompt)
        #expect(reply.contains("Package(name: \"Demo\")"))
    }

    /// Neither a direct answer nor a read-only lookup can make a change: a verdict that sees one goes to a worker.
    @Test func quickLookupsNeverChangeAnything() async throws {
        let workspace = try Workspace()
        let quick = Self.verdict("tools", changesMac: true, calls: [["tool": "create_file", "path": "x.txt", "query": ""]])
        let model = StepModel([], decide: quick)
        let decided = try decision(await run(ActorKind.thinker, "Create x.txt in this folder", in: workspace, model: model.model))
        #expect(decided.kind == .worker)
        #expect(decided.reason == "change request")
        #expect(decided.work?.mayChange == true)
    }

    /// Headless is a one-turn chat: chat → thinker → worker, and the chat replies from the worker's report.
    @Test func headlessRequestsGoChatThinkerWorker() async throws {
        let workspace = try Workspace()
        try workspace.write("Package.swift", "// swift-tools-version: 6.0\nlet package = Package(name: \"Demo\")\n")
        let model = StepModel([
            StepModel.round(StepModel.call("read_file", "Package.swift")),
            ["thought": "The package is named Demo.", "action": "answer", "calls": []],
        ])
        let result = await run(ActorKind.chat, "what does Package.swift declare?", in: workspace, model: model.model)
        #expect(result.status == .completed)
        let templates = model.model.requests.map(\.templateID)
        #expect(templates.first == "think.decide" && templates.last == "chat.reply", "\(templates)")
        #expect(templates.contains("worker.step"))
        let reply = try #require(model.model.requests.last?.prompt)
        #expect(reply.contains("Conclusion: The package is named Demo."))
        #expect(result.taskCount >= 3, "chat, thinker and worker are separate tasks")
    }

    /// A model that cannot fill the decision schema leaves the thinker without a reading: the chat answers directly,
    /// the one action that does nothing on the Mac.
    @Test func withoutAUsableDecisionTheChatAnswersDirectly() async throws {
        let workspace = try Workspace()
        let model = FakeModel(reply: "Autumn leaves fall.")
        let result = await run(ActorKind.chat, "write a haiku about autumn", in: workspace, model: model)
        #expect(EventRendererLike.reply(result) == "Autumn leaves fall.")
        #expect(model.requests.map(\.templateID) == ["think.decide", "respond"])
    }

    @Test(arguments: [("true", "Greet the user"), ("1", ""), ("goa", ""),
                      ("respond, tools", ""), ("respond, tools", "true"), ("a made-up task", "true"),
                      ("Minie handles it", "Minie handles it"), ("Respond to the user's message.", "")])
    func placeholderVerdictAnswersDirectlyWithoutMorePassesOrAWorker(goal: String, needs: String) async throws {
        let workspace = try Workspace()
        let model = FakeModel { request in
            if request.templateID == "think.decide" {
                return .structured(["action": "respond", "needs": .string(needs), "known": "", "missing": .string(needs),
                                    "changes_mac": true, "goal": .string(goal), "think_more": true])
            }
            return .text(["Hello!"])
        }
        let result = await run(ActorKind.chat, "hi", in: workspace, model: model)
        #expect(EventRendererLike.reply(result) == "Hello!")
        #expect(model.requests.map(\.templateID) == ["think.decide", "chat.plain"])
    }

    @Test func chatSessionKeepsTheWholeChat() async throws {
        let workspace = try Workspace()
        let model = FakeModel(reply: "ok")
        var session = ChatSession()
        for index in 1 ... 12 {
            let result = await run(ActorKind.chat, "hello \(index)", in: workspace, model: model, input: try JSONValue.encode(session.input()))
            #expect(session.record(message: "hello \(index)", result: result) == "ok")
        }
        #expect(session.history.count == 24, "nothing is dropped from the session; prompts take what fits")
        // The last turn's thinker saw the first exchange.
        #expect(model.requests.last { $0.templateID == "think.decide" }?.prompt.contains("User: hello 1\n") == true)
        session.reset()
        #expect(session.isEmpty)
    }

    /// The chat's context is the thinker's decision prompt: it grows with the chat, and once the chat outgrows the
    /// prompt it stays full, with the newest turns in it.
    @Test func theChatsContextGrowsThenStaysFull() async throws {
        let workspace = try Workspace()
        let model = FakeModel(contextTokens: 4096) { _ in .text(["Hello there, " + String(repeating: "y", count: 400)]) }
        var session = ChatSession()
        #expect(session.contextUse == nil)
        var uses: [ContextUse] = []
        for index in 1 ... 12 {
            let message = "message \(index) " + String(repeating: "x", count: 400)
            let result = await run(ActorKind.chat, message, in: workspace, model: model, input: try JSONValue.encode(session.input()))
            session.record(message: message, result: result)
            let decide = try #require(model.requests.last { $0.templateID == "think.decide" })
            let use = try #require(session.contextUse)
            #expect(use == ContextUse(tokens: decide.tokens, window: 4096, estimated: true, isFull: use.isFull))
            #expect(decide.prompt.contains("message \(index) "), "the new message is always in")
            uses.append(use)
        }
        #expect(uses[1].tokens > uses[0].tokens, "the second turn carries the first")
        #expect(!uses[0].isFull)
        let last = try #require(uses.last)
        #expect(last.isFull && last.tokens <= ChatContext.promptBudget(contextTokens: 4096), "full, and within the prompt budget")
        let decide = try #require(model.requests.last { $0.templateID == "think.decide" }?.prompt)
        #expect(decide.contains("User: message 11 ") && !decide.contains("User: message 1 "), "the newest turns, the oldest left out")
        session.reset()
        #expect(session.contextUse == nil)
    }
}

/// Reads the reply the CLI would print.
enum EventRendererLike {
    static func reply(_ result: SessionResult) -> String? {
        result.output?.decoded(Reply.self)?.reply
    }
}

/// The thinker thinks in passes: each says whether it wants another look, and the next sees the earlier thinking.
@Suite struct ThinkAgainTests {
    /// One scripted pass: its action, goal and whether it asks for another.
    struct Pass {
        var action: String
        var goal = ""
        var more = false
    }

    /// A model whose `think.decide` passes come from a script, in order (a worker verdict once it runs out);
    /// `think.calls` returns `calls`.
    func scripted(_ passes: [Pass], calls: [JSONValue] = []) -> FakeModel {
        let queue = Mutex(passes)
        return FakeModel { request in
            switch request.templateID {
            case "think.decide":
                let pass = queue.withLock { $0.isEmpty ? Pass(action: "worker") : $0.removeFirst() }
                return .structured(ThinkerTests.verdict(pass.action, goal: pass.goal, thinkMore: pass.more, needs: "need \(pass.action)"))
            case "think.calls": return .structured(["calls": .array(calls)])
            default: return .text(["x"])
            }
        }
    }

    func think(_ text: String, in workspace: Workspace, model: FakeModel, budget: ExecutionBudget = .standard) async throws -> Decision {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Actors.handlers(), model: model))
        let request = SessionRequest(text: text, rootKind: ActorKind.thinker, interface: .test, workingDirectory: workspace.root)
        let result = await dispatcher.run(request, policy: SessionPolicy(budget: budget, workspaceRoots: [workspace.root], interactive: false))
        guard case .structured(let value)? = result.output else { throw FakeError("no decision") }
        return try value.decode(Decision.self)
    }

    func passes(_ model: FakeModel) -> [ModelRequest] {
        model.requests.filter { $0.templateID == "think.decide" }
    }

    @Test func aSurePassDecidesAlone() async throws {
        let workspace = try Workspace()
        let model = scripted([Pass(action: "respond")])
        #expect(try await think("Whassup?", in: workspace, model: model).kind == .respond)
        #expect(passes(model).count == 1)
        #expect(passes(model).first?.temperature == 0, "passes are greedy; they differ by what they are shown")
        #expect(passes(model).first?.prompt.contains("Your thinking so far") == false)
    }

    /// The second pass sees the first, and the last pass decides.
    @Test func anUnsurePassThinksAgainWithItsThinkingInView() async throws {
        let workspace = try Workspace()
        let model = scripted([Pass(action: "respond", more: true), Pass(action: "worker", goal: "Find the largest file here")])
        let decided = try await think("which one is the largest?", in: workspace, model: model)
        #expect(decided.kind == .worker && decided.reason == "model: worker")
        #expect(decided.work?.goal == "Find the largest file here")
        let second = try #require(passes(model).dropFirst().first?.prompt)
        #expect(second.contains("Your thinking so far on this message:\nPass 1: Needs: need respond"), "\(second)")
        #expect(second.contains("Action: respond."))
        #expect(passes(model).count == 2)
    }

    @Test func extraThinkingStopsAfterThreeMorePasses() async throws {
        let workspace = try Workspace()
        let unsure = (0 ..< 6).map { Pass(action: "tools", goal: "Check item \($0)", more: true) }
        let model = scripted(unsure + [Pass(action: "respond")])
        _ = try await think("hmm", in: workspace, model: model)
        #expect(passes(model).count == ThinkerActor.maxExtraPasses + 1)
        #expect(passes(model).last?.prompt.contains("Pass 3:") == true && passes(model).last?.prompt.contains("Pass 4:") == false)
    }

    @Test func repeatedPassStopsWithoutStartingAnotherGeneration() async throws {
        let workspace = try Workspace()
        let pass = Pass(action: "respond", more: true)
        let model = scripted([pass, pass, Pass(action: "worker")])
        let decision = try await think("hello", in: workspace, model: model)
        #expect(decision.kind == .respond)
        #expect(passes(model).count == 2)
    }

    /// A later pass that reads a change request turns the decision into a worker that may make it.
    @Test func theLastPassCarriesTheChangeIntent() async throws {
        let workspace = try Workspace()
        let queue = Mutex([
            ThinkerTests.verdict("respond", thinkMore: true),
            ThinkerTests.verdict("respond", goal: "Add a hello line to NewFile.md", changesMac: true),
        ])
        let model = FakeModel { request in
            request.templateID == "think.decide" ? .structured(queue.withLock { $0.removeFirst() }) : .text(["x"])
        }
        let decided = try await think("add a hello world message there", in: workspace, model: model)
        #expect(decided.kind == .worker && decided.reason == "change request")
        #expect(decided.work?.mayChange == true)
    }
}

/// Regressions from a chat where "the last commit from yesterday" was answered with today's commit, and "are you
/// sure?" was answered from the conversation instead of checked. Both are the model's to get right, with the whole
/// conversation, the facts and instructions in front of it; the code adds the resolved dates.
@Suite struct DoubtedAnswerTests {
    func run(_ text: String, in workspace: Workspace, model: FakeModel, input: ThinkRequest) async throws -> Decision {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Actors.handlers(), model: model))
        let request = SessionRequest(text: text, rootKind: ActorKind.thinker, input: try JSONValue.encode(input), interface: .test, workingDirectory: workspace.root)
        let result = await dispatcher.run(request, policy: SessionPolicy(workspaceRoots: [workspace.root], interactive: false))
        guard case .structured(let value)? = result.output else { throw FakeError("no decision") }
        return try value.decode(Decision.self)
    }

    static let commitTurns = [
        ChatTurn(role: .user, text: "Bring me the last commit from yesterday"),
        ChatTurn(role: .assistant, text: "The last commit from yesterday is f0e8e57, made on 29 September 2026.", checked: true,
                 found: "Asked worker: find the last commit from yesterday\nStatus: done\nFound:\n- f0e8e57 2026-09-29 (git)"),
    ]

    static var yesterday: String {
        let date = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
        return date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
    }

    /// Not only the last six turns: a correction means something only against what came before.
    @Test func theThinkerReadsTheWholeHistoryAndTheChatsFacts() async throws {
        let workspace = try Workspace()
        let history = (1 ... 5).flatMap { index in
            [ChatTurn(role: .user, text: "Question \(index) about the files"), ChatTurn(role: .assistant, text: "Answer \(index).")]
        }
        let model = StepModel([], decide: ThinkerTests.verdict("respond"))
        let facts = ["Current date and time: It is Tuesday, 29 September 2026, 17:25 CEST."]
        _ = try await run("and the first one?", in: workspace, model: model.model, input: ThinkRequest(history: Self.commitTurns + history, environment: facts))
        let request = try #require(model.model.requests.first { $0.templateID == "think.decide" })
        #expect(request.prompt.contains("User: Question 1 about the files") && request.prompt.contains("Assistant (answered without checking the Mac): Answer 5."), "\(request.prompt)")
        #expect(request.prompt.contains("- Current date and time: It is Tuesday, 29 September 2026"), "\(request.prompt)")
        #expect(request.instructions.contains("doubts or corrects an earlier answer"), "checking a doubted answer is the model's instruction, not a wording rule")
    }

    @Test func workerTasksCarryTheDatesTheyName() async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: ThinkerTests.verdict("worker", goal: "Find the last commit from yesterday in the repository"))
        let decided = try await run("Bring me the last commit from yesterday", in: workspace, model: model.model, input: ThinkRequest())
        let work = try #require(decided.work)
        #expect(work.context.contains("The user wrote: Bring me the last commit from yesterday"))
        let dates = try #require(work.context.first { $0.hasPrefix("Dates in this task") })
        #expect(dates.contains("\(Self.yesterday), yesterday"), "\(dates)")
        #expect(dates.components(separatedBy: "yesterday\" is").count == 2, "each phrase once, though goal and message both name it: \(dates)")
    }

    /// The model reads the doubt and writes the check as the goal; the thinker follows it.
    @Test func aDoubtedAnswerIsCheckedWhenTheModelSaysSo() async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: ThinkerTests.verdict("worker", goal: "Find the last commit made on 28 September 2026"))
        let decided = try await run("But Tuesday is today - I need the commit from yesterday", in: workspace, model: model.model,
                                    input: ThinkRequest(history: Self.commitTurns))
        #expect(decided.kind == .worker && decided.reason == "model: worker")
        #expect(decided.work?.goal == "Find the last commit made on 28 September 2026")
        #expect(decided.work?.mayChange == false)
    }
}
