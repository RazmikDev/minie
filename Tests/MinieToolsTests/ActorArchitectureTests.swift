import Foundation
import MinieTesting
import Synchronization
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieActors

/// Model double for architecture tests: each template gets its own scripted behavior.
final class ScriptedModel: Sendable {
    final class Script: Sendable {
        let rounds: Mutex<[JSONValue]>
        let plans: Mutex<[JSONValue]>
        init(rounds: [JSONValue], plans: [JSONValue]) {
            self.rounds = Mutex(rounds)
            self.plans = Mutex(plans)
        }
        func nextRound() -> JSONValue {
            rounds.withLock { $0.isEmpty ? ["thought": "Done.", "action": "answer", "calls": [], "subtasks": []] : $0.removeFirst() }
        }
        func nextPlan() -> JSONValue {
            plans.withLock { $0.isEmpty ? ["subtasks": []] : $0.removeFirst() }
        }
    }

    let model: FakeModel

    /// `brief` is the goal the thinker writes when delegating; empty means "the message itself".
    init(contextTokens: Int = 8192, rounds: [JSONValue] = [], plans: [JSONValue] = [], brief: String = "", extractionFails: Bool = false) {
        let script = Script(rounds: rounds, plans: plans)
        model = FakeModel(contextTokens: contextTokens) { request in
            switch request.templateID {
            case "worker.step": .structured(script.nextRound())
            case "worker.plan": .structured(script.nextPlan())
            case "worker.extract" where extractionFails: .failure(TaskFailure(.invalidStructuredOutput, "The model returned output that does not match the schema."))
            case "worker.extract":
                // Echo the first line that mentions NEEDLE, as an extractor would.
                .structured(["relevant": true, "facts": [["fact": request.prompt.contains("NEEDLE") ? "NEEDLE value is 42" : "nothing special", "line": 7]]])
            case "think.decide": .structured(["needs": "", "known": "", "missing": "", "changes_mac": false, "action": "worker", "goal": .string(brief)])
            case "tools.select": .structured(["tools": []])
            default: .text(["reply"])
            }
        }
    }

    func prompts(_ template: String) -> [ModelRequest] { model.requests.filter { $0.templateID == template } }
}

@Suite struct ActorArchitectureTests {
    func run(_ text: String, in workspace: Workspace, model: ScriptedModel, input: ChatRequest = .init(), budget: ExecutionBudget = .standard) async -> SessionResult {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Actors.handlers(), model: model.model))
        let request = SessionRequest(text: text, rootKind: ActorKind.chat, input: (try? JSONValue.encode(input)) ?? .null, interface: .test, workingDirectory: workspace.root)
        return await dispatcher.run(request, policy: SessionPolicy(budget: budget, workspaceRoots: [workspace.root], interactive: false))
    }

    static func bigFile(lines: Int) -> String {
        (1 ... lines).map { $0 == lines / 2 ? "config NEEDLE = 42" : "filler line \($0) with some ordinary text" }.joined(separator: "\n") + "\n"
    }

    static func read(_ path: String) -> JSONValue {
        ["thought": "Read it.", "action": "call_tools", "calls": [["tool": "read_file", "path": .string(path), "query": ""]], "subtasks": []]
    }

    /// The chat's context never contains raw tool output; the worker's never contains the chat.
    @Test func chatAndWorkerContextsAreSeparate() async throws {
        let workspace = try Workspace()
        try workspace.write("big.log", Self.bigFile(lines: 400))
        let model = ScriptedModel(rounds: [Self.read("big.log")], brief: "Find the NEEDLE value in big.log")
        let history = [ChatTurn(role: .user, text: "SECRET-CHAT-PHRASE hello"), ChatTurn(role: .assistant, text: "hi")]
        let result = await run("what is the needle in that log file?", in: workspace, model: model, input: .init(history: history))
        #expect(result.status == .completed)

        let workerPrompts = model.prompts("worker.step").map(\.prompt).joined()
        #expect(workerPrompts.contains("G Find the NEEDLE value in big.log"))
        #expect(!workerPrompts.contains("SECRET-CHAT-PHRASE"), "the worker sees only its brief")

        let reply = try #require(model.prompts("chat.reply").first?.prompt)
        #expect(reply.contains("- NEEDLE value is 42 (./big.log:L7)"))
        #expect(!reply.contains("filler line"), "raw tool output stays out of the chat's context")
    }

    @Test func largeOutputsAreCondensedByExtractorsBeforeTheNextRound() async throws {
        let workspace = try Workspace()
        try workspace.write("big.log", Self.bigFile(lines: 400))
        let model = ScriptedModel(rounds: [Self.read("big.log"), ["thought": "Done.", "action": "answer", "calls": [], "subtasks": []]])
        let result = await run("what is the needle in the log file big.log?", in: workspace, model: model)
        #expect(!model.prompts("worker.extract").isEmpty)
        let secondDecision = try #require(model.prompts("worker.step").dropFirst().first?.prompt)
        #expect(secondDecision.contains("[condensed by an extractor from"))
        #expect(!secondDecision.contains("filler line 399"))
        #expect(result.usage.tasks >= 3, "chat turn, worker and at least one extractor")
        #expect(result.output?.decoded(Reply.self)?.memory?.contains("- NEEDLE value is 42") == true, "memory uses the labeled form the reply prompt reads")
    }

    /// A failed extraction is neither silent nor a total loss: the reply learns what could not be read.
    @Test func failedExtractionKeepsTheBeginningAndWarns() async throws {
        let workspace = try Workspace()
        try workspace.write("big.log", "FIRST-LINE marker\n" + Self.bigFile(lines: 400))
        let model = ScriptedModel(rounds: [Self.read("big.log")], extractionFails: true)
        let result = await run("what is the needle in the log file big.log?", in: workspace, model: model)
        #expect(result.warnings.contains { $0.code == "extractionFailed" })
        let reply = try #require(model.prompts("chat.reply").first?.prompt)
        #expect(reply.contains("could not condense") && reply.contains("FIRST-LINE marker"))
        #expect(!reply.contains("filler line 399"))
    }

    /// Text larger than one extractor's window is split across child extractors (extractors calling extractors).
    @Test func extractorsRecurseOnTextLargerThanTheirWindow() async throws {
        let workspace = try Workspace()
        try workspace.write("big.log", Self.bigFile(lines: 3_000))
        let model = ScriptedModel(contextTokens: 2_048, rounds: [Self.read("big.log")])
        let result = await run("what is the needle in the log file big.log?", in: workspace, model: model, budget: .generous)
        let extracts = model.prompts("worker.extract")
        #expect(extracts.count >= 3, "one per part (the splitting extractor itself only delegates)")
        #expect(extracts.contains { $0.prompt.contains("part 1/") })
        let tasks = result.usage.tasks
        #expect(tasks >= 5)
    }

    /// The harness monitors the scratchpad; when it fills up, the unresolved rest becomes subtasks for fresh workers.
    @Test func contextPressurePlansSubtasksForFreshWorkers() async throws {
        let workspace = try Workspace()
        for name in ["a", "b", "c"] { try workspace.write("\(name).txt", String(repeating: "\(name) line of ordinary content\n", count: 30)) }
        let model = ScriptedModel(
            contextTokens: 1_500,
            rounds: [["thought": "Read all.", "action": "call_tools", "calls": [
                ["tool": "read_file", "path": "a.txt", "query": ""], ["tool": "read_file", "path": "b.txt", "query": ""], ["tool": "read_file", "path": "c.txt", "query": ""],
            ], "subtasks": []]],
            plans: [["subtasks": ["Summarize the file ./a.txt", "Summarize the file ./b.txt"]]]
        )
        _ = await run("compare the files a.txt, b.txt and c.txt", in: workspace, model: model, budget: .generous)
        #expect(model.prompts("worker.plan").count == 1)
        let subtaskGoals = model.prompts("worker.step").map(\.prompt).filter { $0.contains("G Summarize the file") }
        #expect(subtaskGoals.count >= 2, "each subtask ran in its own worker context")
        #expect(subtaskGoals.allSatisfy { $0.contains("W part of: compare the files") })
    }

    @Test func workerCanChooseToSplit() async throws {
        let workspace = try Workspace()
        try workspace.write("x.txt", "x\n")
        let model = ScriptedModel(rounds: [["thought": "Two independent parts.", "action": "split", "calls": [], "subtasks": ["Count the lines of ./x.txt", "Find the file size of ./x.txt"]]])
        let result = await run("count the lines of x.txt and tell me its size", in: workspace, model: model, budget: .generous)
        #expect(result.status == .completed)
        let goals = model.prompts("worker.step").map(\.prompt)
        #expect(goals.contains { $0.contains("G Count the lines of ./x.txt") })
        #expect(goals.contains { $0.contains("G Find the file size of ./x.txt") })
        let reply = try #require(model.prompts("chat.reply").first?.prompt)
        #expect(reply.contains("Status: done"))
    }

    @Test func cappedBudgetSkipsExtractors() async throws {
        let workspace = try Workspace()
        try workspace.write("big.log", Self.bigFile(lines: 400))
        let model = ScriptedModel(rounds: [Self.read("big.log")])
        let result = await run("what is in the log file big.log?", in: workspace, model: model, budget: .capped)
        #expect(model.prompts("worker.extract").isEmpty)
        #expect(result.usage.generations <= 2)
    }

    @Test func memoryFromEarlierWorkReachesLaterReplies() async throws {
        let workspace = try Workspace()
        let model = ScriptedModel()
        _ = await run("and its unit?", in: workspace, model: model, input: .init(history: [ChatTurn(role: .user, text: "x"), ChatTurn(role: .assistant, text: "42.", checked: true, found: "Asked worker: find NEEDLE\nS done\nF NEEDLE value is 42 @big.log:L7")]))
        let decide = try #require(model.prompts("think.decide").first?.prompt)
        #expect(decide.contains("F NEEDLE value is 42"), "earlier work reaches the thinker's decision")
    }

    @Test func reportRenderingIsCompactAndKeepsChangesAndProblems() {
        let report = WorkReport(
            status: .partial,
            findings: (1 ... 50).map { Finding("fact number \($0)\nsecond line", source: "a.swift:L\($0)") },
            changes: ["Created notes/todo.md"],
            problems: ["read_file(~/x): Approval required"]
        )
        let rendered = report.rendered(limit: 300)
        #expect(rendered.hasPrefix("S partial\nC Created notes/todo.md\nP read_file(~/x): Approval required\nF fact number 1 ⏎ second line @a.swift:L1"))
        #expect(rendered.utf8.count <= 360)
        #expect(rendered.contains("more finding(s) omitted"))
        #expect(WorkRequest(goal: "g", context: ["c"]).rendered == "G g\nW c")
    }
}

@Suite struct ReplyRenderingTests {
    @Test func replyRenderingIsLabeledAndOmitsEmptySections() {
        let report = WorkReport(status: .done, findings: [Finding("threshold = 4", source: "./SlotPool.swift:L8")])
        #expect(report.forReply(limit: 500, changeAsked: true) == "Status: done\nNothing was changed on the Mac.\nFound:\n- threshold = 4 (./SlotPool.swift:L8)")
        let changed = WorkReport(status: .partial, changes: ["Created ./a.txt"], problems: ["Approval required"])
        #expect(!report.forReply(limit: 500).contains("Nothing was changed"), "a question gets no change line")
        #expect(changed.forReply(limit: 500) == "Status: partly done\nChanged on the Mac:\n- Created ./a.txt\nProblems:\n- Approval required")
        let ran = WorkReport(status: .done, conclusion: "Swift 6.4 is installed.", commands: ["swift --version   (in /p, exit status 0)"])
        #expect(ran.forReply(limit: 500, changeAsked: true) == "Status: done\nNothing was changed on the Mac.\nConclusion: Swift 6.4 is installed.\nRan:\n- swift --version   (in /p, exit status 0)")
        #expect(ran.rendered(limit: 500) == "S done\nA Swift 6.4 is installed.\nR swift --version   (in /p, exit status 0)")
        // Reports encoded before these fields existed still decode.
        let old = try? (["status": "done", "findings": [], "changes": [], "problems": []] as JSONValue).decode(WorkReport.self)
        #expect(old?.status == .done && old?.commands.isEmpty == true)
    }

    @Test func sourcesAreRelativeToTheCurrentFolder() {
        #expect(ToolRunner.relative("/work/proj/Sources/A.swift", to: "/work/proj") == "./Sources/A.swift")
        #expect(ToolRunner.relative("/elsewhere/B.swift", to: "/work/proj") == "/elsewhere/B.swift")
    }
}

/// The actors are registered once, and everything else is derived from their declarations.
@Suite struct ActorRegistryTests {
    @Test func everyActorHasOneHandlerForItsKind() {
        let kinds = Actors.handlers().map(\.kind)
        #expect(Set(kinds) == [ActorKind.chat, ActorKind.thinker, ActorKind.toolsSelector, ActorKind.worker, ActorKind.extractor])
        #expect(kinds.count == Set(kinds).count, "one handler per actor")
    }

    @Test func eachRequestIsAddressedToTheActorThatAnswersIt() {
        #expect(ChatRequest.recipient == ChatActor.kind)
        #expect(ThinkRequest.recipient == ThinkerActor.kind)
        #expect(ToolSelectRequest.recipient == ToolsSelectorActor.kind)
        #expect(WorkRequest.recipient == WorkerActor.kind)
        #expect(ExtractRequest.recipient == ExtractorActor.kind)
    }

    @Test func theTraceNamesEachActorFromItsDeclaration() {
        #expect(Actors.traceName(of: ActorKind.chat, under: nil) == ActorName("Chat", fansOut: false))
        #expect(Actors.traceName(of: ActorKind.thinker, under: "Chat") == ActorName("Thinker", fansOut: false))
        #expect(Actors.traceName(of: ActorKind.toolsSelector, under: "Worker") == ActorName("ToolsSelector", fansOut: false))
        #expect(Actors.traceName(of: ActorKind.worker, under: "Chat") == ActorName("Worker", fansOut: false))
        #expect(Actors.traceName(of: ActorKind.worker, under: "Worker") == ActorName("Sub-worker", fansOut: true))
        #expect(Actors.traceName(of: ActorKind.extractor, under: "Sub-worker 2") == ActorName("Extractor", fansOut: true))
        #expect(Actors.traceName(of: "files.list", under: nil) == nil, "a kind no actor handles has no actor name")
    }

    @Test func onlyTheWorkerIsNeverSimplyRunAgain() {
        #expect(WorkerActor.retrySafety == .requiresReconciliation)
        #expect([ChatActor.retrySafety, ThinkerActor.retrySafety, ToolsSelectorActor.retrySafety, ExtractorActor.retrySafety].allSatisfy { $0 == .idempotent })
    }
}
