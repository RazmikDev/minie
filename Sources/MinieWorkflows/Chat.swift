import Foundation
import MinieCore

/// The chat agent: the human-facing layer. It keeps the conversation (recent turns + compact memory of earlier
/// work) and turns worker reports into replies; it decides nothing about tools itself. Each turn asks the thinker
/// whether the message needs actions, and if so hands the thinker's `WorkRequest` to the worker (child tasks with
/// separate contexts). Raw tool output never enters this context. Headless runs do not use this agent at all.
public struct ChatHandler: TaskHandler {
    public struct Input: Codable, Sendable {
        @Default public var history: [ChatTurn]
        /// Compact results of earlier work (labeled `WorkReport` renderings), oldest first. Never raw tool output.
        @Default public var memory: [String]
        /// Delegate to the worker even when the thinker would answer directly.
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
        let contextTokens = await context.contextSize()
        let (history, dropped) = ChatContext.recentHistory(input.history, message: context.request.text, contextTokens: contextTokens)
        let trimmed = dropped > 0 ? [TaskWarning("contextTrimmed", "\(dropped) older turn(s) were left out of the model context.")] : []
        let memory = ChatContext.boundedMemory(input.memory, bytes: TokenEstimate.bytes(forTokens: contextTokens / 5))
        let turn = try await RootTurn(context, contextTokens: contextTokens, history: history)

        if let (work, done) = try await turn.work(history: history, memory: memory, forceAct: input.forceAgent) {
            return try await reply(turn, history: history, memory: memory, work: work, done: done, warnings: trimmed)
        }
        let text = try await turn.respond(history: history)
        return .completed(Reply(text).value, sources: turn.environment.sources, warnings: trimmed)
    }

    /// Rewrites the worker's report for the user, in the conversation's context.
    private func reply(_ turn: RootTurn, history: [ChatTurn], memory: [String], work: WorkRequest, done: WorkOutcome, warnings: [TaskWarning]) async throws -> TaskResult {
        let report = done.report
        await turn.context.progress("Chat: replying from the worker's report", kind: .agent)
        let rendered = report.forReply(limit: TokenEstimate.bytes(forTokens: turn.contextTokens * 7 / 20))
        // The reply prompt keeps the 25 % output reserve: the report is fixed, memory and then history give way.
        let fixed = Prompts.chatReply(turn.message, history: [], memory: [], work: work, report: rendered, environment: turn.environment.lines)
        let fixedTokens = TokenEstimate.tokens(fixed.instructions) + TokenEstimate.tokens(fixed.prompt)
        let (replyMemory, replyHistory) = ChatContext.fitReplyContext(memory: memory, history: Array(history.suffix(Prompts.recentTurns)), available: turn.promptBudget - fixedTokens)
        let request = Prompts.chatReply(turn.message, history: replyHistory, memory: replyMemory, work: work, report: rendered, environment: turn.environment.lines)
        let text = try await turn.context.generateText(request, streamToUser: true)
        // What the chat agent keeps for later turns: the task and its compact report, never raw output. Memory is
        // read by the reply prompt (the human boundary), so it uses the labeled form the small model reads reliably.
        let remembered = "Asked worker: \(work.goal.singleLine)\n" + report.forReply(limit: 600)
        return TaskResult(
            status: report.status.completion,
            value: Reply(text, memory: remembered, report: report).value,
            warnings: warnings + done.warnings,
            sources: (turn.environment.sources + done.sources).deduplicated()
        )
    }
}

/// How the chat agent fits a conversation into the model's window: history and memory yield in a fixed order,
/// and every budget derives from the context size.
enum ChatContext {
    /// The most recent turns that fit half of the prompt budget after the message itself, and how many were dropped.
    static func recentHistory(_ history: [ChatTurn], message: String, contextTokens: Int) -> (kept: [ChatTurn], dropped: Int) {
        let promptBudget = RootTurn.promptBudget(contextTokens: contextTokens)
        let requestTokens = RootTurn.requestTokens(message)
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
    /// memory, until both fit `available` tokens.
    static func fitReplyContext(memory: [String], history: [ChatTurn], available: Int) -> ([String], [ChatTurn]) {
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
        history.append(ChatTurn(role: .assistant, text: reply.reply))
        if history.count > maxTurns { history.removeFirst(history.count - maxTurns) }
        if let remembered = reply.memory {
            memory.append(remembered)
            if memory.count > maxMemory { memory.removeFirst(memory.count - maxMemory) }
        }
        return reply.reply
    }

    public mutating func reset() {
        history.removeAll()
        memory.removeAll()
    }
}
