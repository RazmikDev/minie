import Foundation
import MinieCore

/// The chat as a dispatcher task: one conversation turn (`ChatHandler.Input` → `Reply`). Every natural-language
/// request starts here; headless `minie "request"` is a one-turn chat with an empty conversation.
public struct ChatHandler: TaskHandler {
    public struct Input: Codable, Sendable {
        @Default public var history: [ChatTurn]
        /// Compact results of earlier work (labeled `WorkReport` renderings), oldest first. Never raw tool output.
        @Default public var memory: [String]
        /// Hand the message to a worker even when the thinker would answer directly (`--agent`).
        @Default public var forceAgent: Bool

        public init(history: [ChatTurn] = [], memory: [String] = [], forceAgent: Bool = false) {
            self.history = history
            self.memory = memory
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
        let (history, dropped) = ChatContext.recentHistory(input.history, message: message, contextTokens: contextTokens)
        let trimmed = dropped > 0 ? [TaskWarning("contextTrimmed", "\(dropped) older turn(s) were left out of the model context.")] : []
        let memory = ChatContext.boundedMemory(input.memory, bytes: TokenEstimate.bytes(forTokens: contextTokens / 5))
        let environment = await EnvironmentContext.gather(context, message: message, history: history)

        let decision = try await think(history: history, memory: memory, environment: environment.lines, forceAct: input.forceAgent)
        switch decision.kind {
        case .respond:
            break
        case .tools:
            let outcome = await lookUp(decision.calls, goal: decision.goal)
            return try await reply(history: history, memory: memory, environment: environment, task: WorkRequest(goal: decision.goal), performer: .tools, outcome: outcome, warnings: trimmed)
        case .worker:
            guard let work = decision.work else { break }
            let outcome = try await runWorker(work)
            return try await reply(history: history, memory: memory, environment: environment, task: work, performer: .worker, outcome: outcome, warnings: trimmed)
        }
        let (text, contextUse) = try await answer(Prompts.respond(message, history: history, memory: memory, environment: environment.lines), window: contextTokens)
        return .completed(Reply(text, contextUse: contextUse).value, sources: environment.sources, warnings: trimmed)
    }

    /// Streams the answer the user reads and measures the chat's own context for this turn: the prompt it answered
    /// from plus the answer, as the model counted them.
    private func answer(_ request: ModelRequest, window: Int) async throws -> (text: String, contextUse: ContextUse) {
        let generated = try await context.generateTextWithUsage(request, streamToUser: true)
        return (generated.text, ContextUse(request, answer: generated.text, usage: generated.usage, window: window))
    }

    // MARK: The three actions

    /// Asks the thinker, with everything the chat itself sees: the whole trimmed history, memory and the environment
    /// facts. Without a decision the safe default is to answer; nothing is looked up or changed.
    private func think(history: [ChatTurn], memory: [String], environment: [String], forceAct: Bool) async throws -> Decision {
        let (decision, _) = try await delegate(WorkflowKind.think, key: "think", title: "Thinking",
                                               input: ThinkRequest(history: history, memory: memory, environment: environment, forceAct: forceAct), as: Decision.self)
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
    private func reply(history: [ChatTurn], memory: [String], environment: EnvironmentContext, task: WorkRequest, performer: Prompts.Performer, outcome: WorkOutcome, warnings: [TaskWarning]) async throws -> TaskResult {
        let report = outcome.report
        await announce(performer == .tools ? "replying from the tools' results" : "replying from the worker's report")
        let contextTokens = await contextTokens()
        let rendered = report.forReply(limit: TokenEstimate.bytes(forTokens: contextTokens * 7 / 20), changeAsked: task.mayChange)
        // A change was asked for and none happened (refused, blocked, failed): the reply must say so.
        let missingChange = task.mayChange && report.changes.isEmpty && report.commands.isEmpty ? report.problems : nil
        // The reply prompt keeps the 25 % output reserve: the report is fixed, memory and then history give way.
        let fixed = Prompts.chatReply(message, history: [], memory: [], task: task, performer: performer, report: rendered, environment: environment.lines, missingChange: missingChange)
        let fixedTokens = TokenEstimate.tokens(fixed.instructions) + TokenEstimate.tokens(fixed.prompt)
        let available = Self.promptBudget(contextTokens: contextTokens) - fixedTokens
        let (replyMemory, replyHistory) = ChatContext.fit(memory: memory, history: Array(history.suffix(Prompts.recentTurns)), available: available)
        let request = Prompts.chatReply(message, history: replyHistory, memory: replyMemory, task: task, performer: performer, report: rendered, environment: environment.lines, missingChange: missingChange)
        let text: String
        let contextUse: ContextUse
        var replyWarnings: [TaskWarning] = []
        do {
            (text, contextUse) = try await answer(request, window: contextTokens)
        } catch let failure as TaskFailure {
            // The work is done even if the reply cannot be written: show the report itself rather than lose it.
            text = "I couldn't write a reply (\(failure.message)). This is what was found:\n" + report.forReply(limit: TokenEstimate.bytes(forTokens: contextTokens), changeAsked: task.mayChange)
            contextUse = ContextUse(request, answer: text, usage: nil, window: contextTokens)
            replyWarnings.append(TaskWarning("replyFailed", "The reply could not be generated; the report is shown instead: \(failure.message)"))
        }
        // What the chat keeps for later turns: the task and its compact report, never raw output. Memory is read by
        // the reply prompt (the human boundary), so it uses the labeled form the small model reads reliably.
        let remembered = "\(performer == .tools ? "Looked up" : "Asked worker"): \(task.goal.singleLine)\n" + report.forReply(limit: 600, changeAsked: task.mayChange)
        return TaskResult(
            status: report.status.completion,
            value: Reply(text, memory: remembered, report: report, contextUse: contextUse).value,
            warnings: warnings + outcome.warnings + replyWarnings,
            sources: (environment.sources + outcome.sources).deduplicated()
        )
    }
}

/// How the chat agent fits a conversation into the model's window: history and memory yield in a fixed order,
/// and every budget derives from the context size.
enum ChatContext {
    /// The most recent turns that fit half of the prompt budget after the message itself, and how many were dropped.
    static func recentHistory(_ history: [ChatTurn], message: String, contextTokens: Int) -> (kept: [ChatTurn], dropped: Int) {
        let promptBudget = ChatAgent.promptBudget(contextTokens: contextTokens)
        let requestTokens = ChatAgent.requestTokens(message)
        var kept: [ChatTurn] = []
        var spent = requestTokens
        var dropped = 0
        for turn in history.reversed() {
            let cost = TokenEstimate.tokens(turn.text) + 4
            if spent + cost > promptBudget / 2 + requestTokens { dropped += 1; continue }
            kept.insert(turn, at: 0)
            spent += cost
        }
        return (kept, dropped)
    }

    /// Most recent memory entries that fit `bytes`, oldest first.
    static func boundedMemory(_ memory: [String], bytes: Int) -> [String] {
        var kept: [String] = []
        var used = 0
        for entry in memory.reversed() {
            if used + entry.utf8.count > bytes { break }
            kept.insert(entry, at: 0)
            used += entry.utf8.count
        }
        return kept
    }

    /// Trims memory (oldest first, down to a floor of two entries), then history (oldest first), then the rest of
    /// memory, until both fit `available` tokens. The reply and the thinker's decision fit theirs this way.
    static func fit(memory: [String], history: [ChatTurn], available: Int) -> ([String], [ChatTurn]) {
        var memory = memory
        var history = history
        func cost() -> Int {
            memory.reduce(0) { $0 + TokenEstimate.tokens($1) + 2 } + history.reduce(0) { $0 + TokenEstimate.tokens($1.text) + 4 }
        }
        while cost() > available, memory.count > 2 { memory.removeFirst() }
        while cost() > available, !history.isEmpty { history.removeFirst() }
        while cost() > available, !memory.isEmpty { memory.removeFirst() }
        return (memory, history)
    }
}

/// The conversation an interface keeps between chat turns: what the chat agent needs as input, and how a turn's
/// result is folded back in. Interfaces (terminal chat, later the app) own one of these per conversation, so the
/// chat agent is pluggable: headless runs simply never create one.
public struct ChatSession: Sendable, Hashable {
    public private(set) var history: [ChatTurn]
    public private(set) var memory: [String]
    /// How much of the model's window the chat's context took on the last recorded turn; nil before the first.
    public private(set) var contextUse: ContextUse?
    /// Turns kept (user and assistant each count as one).
    public var maxTurns: Int
    /// Compact work results kept.
    public var maxMemory: Int

    public init(history: [ChatTurn] = [], memory: [String] = [], maxTurns: Int = 20, maxMemory: Int = 12) {
        self.history = history
        self.memory = memory
        self.maxTurns = maxTurns
        self.maxMemory = maxMemory
    }

    public var isEmpty: Bool { history.isEmpty && memory.isEmpty }

    /// Input for the next chat turn.
    public func input(forceAgent: Bool = false) -> ChatHandler.Input {
        ChatHandler.Input(history: history, memory: memory, forceAgent: forceAgent)
    }

    /// Folds a finished turn in: the exchange joins the history and any compact work result the memory. A turn
    /// without a reply (failed, cancelled) leaves the conversation as it was. Returns the reply that was kept.
    @discardableResult
    public mutating func record(message: String, result: SessionResult) -> String? {
        guard result.status == .completed || result.status == .partial, let reply = result.output?.decoded(Reply.self) else { return nil }
        history.append(ChatTurn(role: .user, text: message))
        history.append(ChatTurn(role: .assistant, text: reply.reply, checked: reply.report != nil))
        if history.count > maxTurns { history.removeFirst(history.count - maxTurns) }
        if let remembered = reply.memory {
            memory.append(remembered)
            if memory.count > maxMemory { memory.removeFirst(memory.count - maxMemory) }
        }
        contextUse = reply.contextUse ?? contextUse
        return reply.reply
    }

    public mutating func reset() {
        history.removeAll()
        memory.removeAll()
        contextUse = nil
    }
}
