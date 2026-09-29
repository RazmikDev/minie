import Foundation
import MinieCore

/// The chat as a dispatcher task: one conversation turn (`ChatHandler.Input` → `Reply`). Every natural-language
/// request starts here; headless `minie "request"` is a one-turn chat with an empty conversation.
public struct ChatHandler: TaskHandler {
    public struct Input: Codable, Sendable {
        /// The whole chat, oldest first; assistant turns carry the results they were answered from.
        @Default public var history: [ChatTurn]
        /// Hand the message to a worker even when the thinker would answer directly (`--agent`).
        @Default public var forceAgent: Bool

        public init(history: [ChatTurn] = [], forceAgent: Bool = false) {
            self.history = history
            self.forceAgent = forceAgent
        }
    }

    public let kind = WorkflowKind.chat
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let input = (try? context.task.input.decode(Input.self)) ?? Input()
        return try await ChatAgent(context).turn(input)
    }
}

/// The chat: holds the conversation (recent turns and compact memory of earlier work, handed in by the interface
/// as `ChatSession`) and talks to the user. Each new message makes it think: it asks the `ThinkerAgent`, which
/// returns one of three actions, and then the chat itself either responds right away, runs the few read-only calls
/// the thinker prepared and responds from their results, or hands the task to a `WorkerAgent` and waits for its
/// report. Raw tool output never enters the chat's context; it sees findings and reports only.
final class ChatAgent: LocalAgent, @unchecked Sendable {
    init(_ context: TaskContext) {
        super.init(context, role: "Chat")
    }

    /// Reserve 25 % of the window for output; what remains is the prompt budget.
    static func promptBudget(contextTokens: Int) -> Int { contextTokens * 3 / 4 }

    static func requestTokens(_ message: String) -> Int {
        TokenEstimate.tokens(message) + TokenEstimate.tokens(Prompts.assistantInstructions)
    }

    private var message: String { context.request.text }

    func turn(_ input: ChatHandler.Input) async throws -> TaskResult {
        let contextTokens = await contextTokens()
        let promptBudget = Self.promptBudget(contextTokens: contextTokens)
        let requestTokens = Self.requestTokens(message)
        // Fails before any generation when the message alone overflows the prompt budget.
        guard requestTokens < promptBudget else {
            throw TaskFailure(.contextTooLarge, "The request is too long for the local model (about \(requestTokens) tokens, limit \(promptBudget)).")
        }
        let history = input.history
        let environment = await EnvironmentContext.gather(context, message: message, history: history)

        let decision = try await think(history: history, environment: environment.lines, forceAct: input.forceAgent)
        switch decision.kind {
        case .respond:
            break
        case .tools:
            let outcome = await lookUp(decision.calls, goal: decision.goal)
            return try await reply(history: history, environment: environment, task: WorkRequest(goal: decision.goal), performer: .tools, outcome: outcome, contextUse: decision.contextUse)
        case .worker:
            guard let work = decision.work else { break }
            let outcome = try await runWorker(work)
            return try await reply(history: history, environment: environment, task: work, performer: .worker, outcome: outcome, contextUse: decision.contextUse)
        }
        func respond(_ history: [ChatTurn]) -> ModelRequest {
            Prompts.respond(message, history: history, memory: history.compactMap(\.found), environment: environment.lines)
        }
        let text = try await answer(respond(ChatContext.recent(history, fitting: promptBudget, in: respond)))
        return .completed(Reply(text, contextUse: decision.contextUse).value, sources: environment.sources)
    }

    /// Streams the answer the user reads.
    private func answer(_ request: ModelRequest) async throws -> String {
        try await context.generateText(request, streamToUser: true)
    }

    // MARK: The three actions

    /// Asks the thinker, with everything the chat itself sees: the whole trimmed history, memory and the environment
    /// facts. Without a decision the safe default is to answer; nothing is looked up or changed.
    private func think(history: [ChatTurn], environment: [String], forceAct: Bool) async throws -> Decision {
        let (decision, _) = try await delegate(WorkflowKind.think, key: "think", title: "Thinking",
                                               input: ThinkRequest(history: history, environment: environment, forceAct: forceAct), as: Decision.self)
        return decision ?? .respond("the thinker did not return a decision")
    }

    /// Runs the thinker's read-only calls, in parallel, after vetting them again at the chat's own boundary: the
    /// chat runs nothing the gate would refuse, whoever proposed it. Large outputs are condensed by extraction
    /// subagents, so the chat reads facts, not raw text.
    private func lookUp(_ proposed: [ToolCall], goal: String) async -> WorkOutcome {
        let contextTokens = await contextTokens()
        let runner = ToolRunner(context)
        let subagents = Subagents(context: context, extractCapacity: TokenEstimate.bytes(forTokens: contextTokens / 2))
        let vetting = CallVetting(workingDirectory: context.workingDirectory, allowed: CallVetting.allowed(mayChange: false, readOnly: true),
                                  roots: context.policy.workspaceRoots, request: message + "\n" + goal, readOnly: true)
        var scratchpad = Scratchpad()
        var calls: [ToolCall] = []
        for call in proposed.prefix(LookupCalls.maxCalls) {
            switch vetting.vet(call) {
            case .success(let call): if scratchpad.admit(call) { calls.append(call) }
            case .failure(let rejection): scratchpad.reject(rejection, thought: nil)
            }
        }
        if !calls.isEmpty {
            let share = await subagents.rawLimit(share: max(400, TokenEstimate.bytes(forTokens: contextTokens * 2 / 5) / calls.count))
            await context.progress(calls.count == 1 ? calls[0].progressMessage : "Running \(calls.count) tools in parallel: " + calls.map(\.signature).joined(separator: ", "), kind: .tool)
            let attempts = await runner.attemptInParallel(calls, limit: share)
            for (call, attempt) in zip(calls, attempts) { scratchpad.record(call, attempt) }
            await subagents.condense(&scratchpad, goal: goal)
        }
        return WorkOutcome(report: scratchpad.report(conclusion: nil, keepGrounding: true), warnings: scratchpad.warnings, sources: scratchpad.sources.deduplicated())
    }

    /// Hands the task to a worker (its own task and context) and waits for the report.
    private func runWorker(_ work: WorkRequest) async throws -> WorkOutcome {
        await announce("waiting for a worker: \(work.goal.singleLine)")
        let (report, result) = try await delegate(WorkflowKind.worker, key: "work", title: "Worker: \(work.goal.singleLine)", input: work, as: WorkReport.self)
        return WorkOutcome(report: report ?? WorkReport(status: .failed, problems: result.failures.map(\.message)), warnings: result.warnings, sources: result.sources)
    }

    // MARK: Replying

    /// Rewrites what the tools or the worker found for the user, in the conversation's context.
    private func reply(history: [ChatTurn], environment: EnvironmentContext, task: WorkRequest, performer: Prompts.Performer, outcome: WorkOutcome, contextUse: ContextUse?) async throws -> TaskResult {
        let report = outcome.report
        await announce(performer == .tools ? "replying from the tools' results" : "replying from the worker's report")
        let contextTokens = await contextTokens()
        let rendered = report.forReply(limit: TokenEstimate.bytes(forTokens: contextTokens * 7 / 20), changeAsked: task.mayChange)
        // A change was asked for and none happened (refused, blocked, failed): the reply must say so.
        let missingChange = task.mayChange && report.changes.isEmpty && report.commands.isEmpty ? report.problems : nil
        // The reply prompt keeps the 25 % output reserve: the report is fixed, the chat fills the rest.
        func request(_ history: [ChatTurn]) -> ModelRequest {
            Prompts.chatReply(message, history: history, memory: history.compactMap(\.found), task: task, performer: performer, report: rendered, environment: environment.lines, missingChange: missingChange)
        }
        let replyHistory = ChatContext.recent(history, fitting: Self.promptBudget(contextTokens: contextTokens), in: request)
        let text: String
        var replyWarnings: [TaskWarning] = []
        do {
            text = try await answer(request(replyHistory))
        } catch let failure as TaskFailure {
            // The work is done even if the reply cannot be written: show the report itself rather than lose it.
            text = "I couldn't write a reply (\(failure.message)). This is what was found:\n" + report.forReply(limit: TokenEstimate.bytes(forTokens: contextTokens), changeAsked: task.mayChange)
            replyWarnings.append(TaskWarning("replyFailed", "The reply could not be generated; the report is shown instead: \(failure.message)"))
        }
        // What the chat keeps for later turns: the task and its compact report, never raw output. Memory is read by
        // the reply prompt (the human boundary), so it uses the labeled form the small model reads reliably.
        let remembered = "\(performer == .tools ? "Looked up" : "Asked worker"): \(task.goal.singleLine)\n" + report.forReply(limit: 600, changeAsked: task.mayChange)
        return TaskResult(
            status: report.status.completion,
            value: Reply(text, memory: remembered, report: report, contextUse: contextUse).value,
            warnings: outcome.warnings + replyWarnings,
            sources: (environment.sources + outcome.sources).deduplicated()
        )
    }
}

/// How the chat fits a prompt: one rule for every prompt that reads it.
enum ChatContext {
    /// The newest turns whose `prompt` fits `budget`, oldest first. A full chat stays full: each new turn pushes the
    /// oldest out.
    static func recent(_ turns: [ChatTurn], fitting budget: Int, in prompt: ([ChatTurn]) -> ModelRequest) -> [ChatTurn] {
        // The turns' own estimate gets close; the prompt as built (labels, headings) decides.
        var kept = ArraySlice(tail(turns, fitting: budget - prompt([]).tokens))
        while !kept.isEmpty, prompt(Array(kept)).tokens > budget { kept.removeFirst() }
        return Array(kept)
    }

    /// The newest turns whose own tokens fit `tokens`.
    static func tail(_ turns: [ChatTurn], fitting tokens: Int) -> [ChatTurn] {
        var kept: [ChatTurn] = []
        var spent = 0
        for turn in turns.reversed() {
            spent += turn.tokens
            if spent > tokens { break }
            kept.append(turn)
        }
        return kept.reversed()
    }
}

extension ModelRequest {
    /// The estimate prompts are fitted with.
    var tokens: Int { TokenEstimate.tokens(instructions) + TokenEstimate.tokens(prompt) }
}

/// The conversation an interface keeps between chat turns: what the chat agent needs as input, and how a turn's
/// result is folded back in. Interfaces (terminal chat, later the app) own one of these per conversation, so the
/// chat agent is pluggable: headless runs simply never create one. The whole chat is kept; each prompt takes the
/// newest turns that fit.
public struct ChatSession: Sendable, Hashable {
    public private(set) var history: [ChatTurn]
    /// How much of the model's window the chat took on the last recorded turn; nil before the first.
    public private(set) var contextUse: ContextUse?

    public init(history: [ChatTurn] = []) {
        self.history = history
    }

    public var isEmpty: Bool { history.isEmpty }

    /// Input for the next chat turn.
    public func input(forceAgent: Bool = false) -> ChatHandler.Input {
        ChatHandler.Input(history: history, forceAgent: forceAgent)
    }

    /// Folds a finished turn in: the exchange joins the chat, the reply with the results it was answered from. A
    /// turn without a reply (failed, cancelled) leaves the conversation as it was. Returns the reply that was kept.
    @discardableResult
    public mutating func record(message: String, result: SessionResult) -> String? {
        guard result.status == .completed || result.status == .partial, let reply = result.output?.decoded(Reply.self) else { return nil }
        history.append(ChatTurn(role: .user, text: message))
        history.append(ChatTurn(role: .assistant, text: reply.reply, checked: reply.report != nil, found: reply.memory))
        contextUse = reply.contextUse ?? contextUse
        return reply.reply
    }

    public mutating func reset() {
        history.removeAll()
        contextUse = nil
    }
}
