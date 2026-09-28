import Foundation
import MinieCore
import MinieTools

extension WorkflowKind {
    /// Chat agent: one conversation turn (`ChatHandler.Input` → `{reply, memory?, report?}`).
    public static let chat: TaskKind = "chat"
}

/// The chat agent: the human-facing layer. It keeps the conversation (recent turns + compact memory of earlier
/// work) and turns worker reports into replies; it decides nothing about tools itself. Each turn asks the thinker
/// whether the message needs actions, and if so hands the thinker's `WorkRequest` to the worker (child tasks with
/// separate contexts). Raw tool output never enters this context. Headless runs do not use this agent at all.
public struct ChatHandler: TaskHandler {
    public struct Input: Codable, Sendable {
        public var history: [ChatTurn]
        /// Compact results of earlier work (labeled `WorkReport` renderings), oldest first. Never raw tool output.
        public var memory: [String]
        /// Delegate to the worker even when the thinker would answer directly.
        public var forceAgent: Bool

        public init(history: [ChatTurn] = [], memory: [String] = [], forceAgent: Bool = false) {
            self.history = history
            self.memory = memory
            self.forceAgent = forceAgent
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            history = try container.decodeIfPresent([ChatTurn].self, forKey: .history) ?? []
            memory = try container.decodeIfPresent([String].self, forKey: .memory) ?? []
            forceAgent = try container.decodeIfPresent(Bool.self, forKey: .forceAgent) ?? false
        }
    }

    public let kind = WorkflowKind.chat
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let input = (try? context.task.input.decode(Input.self)) ?? Input()
        let message = context.request.text
        let contextTokens = await context.model?.contextSize() ?? 4096
        // Reserve 25 % for output; spend at most half of the rest on history.
        let promptBudget = contextTokens * 3 / 4
        let requestTokens = TokenEstimate.tokens(message) + TokenEstimate.tokens(Prompts.assistantInstructions)
        guard requestTokens < promptBudget else {
            throw TaskFailure(.contextTooLarge, "The request is too long for the local model (about \(requestTokens) tokens, limit \(promptBudget)).")
        }
        var history: [ChatTurn] = []
        var spent = requestTokens
        var dropped = 0
        for turn in input.history.reversed() {
            let cost = TokenEstimate.tokens(turn.text) + 4
            if spent + cost > promptBudget / 2 + requestTokens { dropped += 1; continue }
            history.insert(turn, at: 0)
            spent += cost
        }
        let trimmed = dropped > 0 ? [TaskWarning("contextTrimmed", "\(dropped) older turn(s) were left out of the model context.")] : []
        let memory = Self.boundedMemory(input.memory, bytes: TokenEstimate.bytes(forTokens: contextTokens / 5))
        var environment = await EnvironmentContext.gather(context, includeComputer: EnvironmentContext.asksAboutComputer(message, history: history))
        environment.lines.insert("Session: " + context.constants.summary(), at: 0)

        let decision = try await Delegation.think(context, history: history, memory: memory, forceAct: input.forceAgent)
        if decision.kind != .respond, let work = decision.work {
            let done = try await Delegation.work(context, work)
            // The worker reports the request does not concern this folder: answer directly after all.
            if done.report.status != .notApplicable {
                return try await reply(context, message: message, history: history, memory: memory, environment: environment, work: work, done: done, warnings: trimmed)
            }
        }
        let request = Prompts.respond(message, history: history, environment: environment.lines)
        let text = try await context.generateText(request, streamToUser: true)
        return .completed(.structured(["reply": .string(text)]), sources: environment.sources, warnings: trimmed)
    }

    /// Rewrites the worker's report for the user, in the conversation's context.
    func reply(_ context: TaskContext, message: String, history: [ChatTurn], memory: [String], environment: (lines: [String], sources: [SourceReference]), work: WorkRequest, done: Delegation.Work, warnings: [TaskWarning]) async throws -> TaskResult {
        let report = done.report
        await context.progress("Chat: replying from the worker's report", kind: .agent)
        let contextTokens = await context.model?.contextSize() ?? 4096
        let rendered = report.forReply(limit: TokenEstimate.bytes(forTokens: contextTokens * 7 / 20))
        // The reply prompt keeps the 25 % output reserve: the report is fixed, memory and then history give way.
        var replyRequest = Prompts.chatReply(message, history: [], memory: [], work: work, report: rendered, environment: environment.lines)
        let fixed = TokenEstimate.tokens(replyRequest.instructions) + TokenEstimate.tokens(replyRequest.prompt)
        let (replyMemory, replyHistory) = Self.fitReplyContext(memory: memory, history: Array(history.suffix(6)), available: contextTokens * 3 / 4 - fixed)
        replyRequest = Prompts.chatReply(message, history: replyHistory, memory: replyMemory, work: work, report: rendered, environment: environment.lines)
        let text = try await context.generateText(replyRequest, streamToUser: true)
        // What the chat agent keeps for later turns: the task and its compact report, never raw output. Memory is
        // read by the reply prompt (the human boundary), so it uses the labeled form the small model reads reliably.
        let remembered = "Asked worker: \(work.goal.singleLine)\n" + report.forReply(limit: 600)
        return TaskResult(
            status: report.status == .done ? .completed : .partial,
            value: .structured(["reply": .string(text), "memory": .string(remembered), "report": try JSONValue.encode(report)]),
            warnings: warnings + done.warnings,
            sources: Agent.dedupe(environment.sources + done.sources)
        )
    }

    /// Trims memory (oldest first) and then history (oldest first) until both fit `available` tokens.
    static func fitReplyContext(memory: [String], history: [ChatTurn], available: Int) -> ([String], [ChatTurn]) {
        var memory = memory
        var history = history
        func cost() -> Int {
            memory.reduce(0) { $0 + TokenEstimate.tokens($1) + 2 } + history.reduce(0) { $0 + TokenEstimate.tokens($1.text) + 4 }
        }
        // Memory yields first down to a floor of two entries; then history; then the rest of memory.
        while cost() > available, memory.count > 2 { memory.removeFirst() }
        while cost() > available, !history.isEmpty { history.removeFirst() }
        while cost() > available, !memory.isEmpty { memory.removeFirst() }
        return (memory, history)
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
        guard result.status == .completed || result.status == .partial,
              case .structured(let value)? = result.output, let reply = value["reply"]?.stringValue
        else { return nil }
        history.append(ChatTurn(role: .user, text: message))
        history.append(ChatTurn(role: .assistant, text: reply))
        if history.count > maxTurns { history.removeFirst(history.count - maxTurns) }
        if let remembered = value["memory"]?.stringValue {
            memory.append(remembered)
            if memory.count > maxMemory { memory.removeFirst(memory.count - maxMemory) }
        }
        return reply
    }

    public mutating func reset() {
        history.removeAll()
        memory.removeAll()
    }
}
