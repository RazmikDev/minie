import Foundation
import MinieCore

/// The chat: one conversation turn (`ChatRequest` → `Reply`). It holds the conversation (recent turns and compact
/// memory of earlier work, handed in by the interface as `ChatSession`) and is the only actor that talks to the user.
/// Every natural-language request starts here; a one-time `minie "request"` is a one-turn chat with an empty
/// conversation. Each new message makes it think: it asks the thinker, which returns one of three actions, and then
/// the chat itself either responds right away, runs the few read-only calls the thinker prepared and responds from
/// their results, or hands the task to a worker and waits for its report. Raw tool output never enters the chat's
/// context; it sees findings and reports only.
final class ChatActor: LocalActor, TaskActor, @unchecked Sendable {
    static let name = "Chat"

    private let request: ChatRequest

    init(_ context: TaskContext, request: ChatRequest) {
        self.request = request
        super.init(context, role: Self.name)
    }

    private static func requestTokens(_ message: String) -> Int {
        TokenEstimate.tokens(message) + TokenEstimate.tokens(Prompts.assistantInstructions)
    }

    private var message: String { context.request.text }

    func run() async throws -> ActorOutcome<Reply> {
        let contextTokens = await contextTokens()
        let promptBudget = ChatContext.promptBudget(contextTokens: contextTokens)
        let requestTokens = Self.requestTokens(message)
        // Fails before any generation when the message alone overflows the prompt budget.
        guard requestTokens < promptBudget else {
            throw TaskFailure(.contextTooLarge, "The request is too long for the local model (about \(requestTokens) tokens, limit \(promptBudget)).")
        }
        let history = request.history
        let environment = await EnvironmentContext.gather(context, message: message, history: history)

        let decision = try await think(history: history, environment: environment.lines)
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
        return ActorOutcome(value: Reply(text, contextUse: decision.contextUse), sources: environment.sources)
    }

    /// Streams the answer the user reads.
    private func answer(_ request: ModelRequest) async throws -> String {
        try await generateText(request, streamToUser: true)
    }

    // MARK: The three actions

    /// Asks the thinker, with everything the chat itself sees: the whole trimmed history, memory and the environment
    /// facts. Without a decision the safe default is to answer; nothing is looked up or changed.
    private func think(history: [ChatTurn], environment: [String]) async throws -> Decision {
        let (decision, _) = try await delegate(ThinkRequest(history: history, environment: environment), key: "think", title: "Thinking")
        return decision ?? .respond("the thinker did not return a decision")
    }

    /// Runs the thinker's read-only calls, in parallel, after vetting them again at the chat's own boundary: the
    /// chat runs nothing the gate would refuse, whoever proposed it. Large outputs are condensed by
    /// extractors, so the chat reads facts, not raw text.
    private func lookUp(_ proposed: [ToolCall], goal: String) async -> ActorOutcome<WorkReport> {
        let contextTokens = await contextTokens()
        let runner = ToolRunner(context)
        let children = ChildActors(context: context, extractCapacity: TokenEstimate.bytes(forTokens: contextTokens / 2))
        let vetting = CallVetting(workingDirectory: context.workingDirectory, allowed: CallVetting.allowed(mayChange: false, readOnly: true),
                                  roots: context.policy.workspaceRoots, request: message + "\n" + goal, readOnly: true)
        var scratchpad = Scratchpad()
        var calls: [ToolCall] = []
        for call in proposed.prefix(Decision.maxLookupCalls) {
            switch vetting.vet(call) {
            case .success(let call): if scratchpad.admit(call) { calls.append(call) }
            case .failure(let rejection): scratchpad.reject(rejection, thought: nil)
            }
        }
        if !calls.isEmpty {
            let share = await children.rawLimit(share: max(400, TokenEstimate.bytes(forTokens: contextTokens * 2 / 5) / calls.count))
            await context.progress(calls.count == 1 ? calls[0].progressMessage : "Running \(calls.count) tools in parallel: " + calls.map(\.signature).joined(separator: ", "), kind: .tool)
            let attempts = await runner.attemptInParallel(calls, limit: share)
            for (call, attempt) in zip(calls, attempts) { scratchpad.record(call, attempt) }
            await children.condense(&scratchpad, goal: goal)
        }
        return ActorOutcome(value: scratchpad.report(conclusion: nil, keepGrounding: true), warnings: scratchpad.warnings, sources: scratchpad.sources.deduplicated())
    }

    /// Hands the task to a worker (its own task and context) and waits for the report.
    private func runWorker(_ work: WorkRequest) async throws -> ActorOutcome<WorkReport> {
        await announce("waiting for a worker: \(work.goal.singleLine)")
        let (report, result) = try await delegate(work, key: "work", title: "Worker: \(work.goal.singleLine)")
        return ActorOutcome(value: report ?? WorkReport(status: .failed, problems: result.failures.map(\.message)), warnings: result.warnings, sources: result.sources)
    }

    // MARK: Replying

    /// Rewrites what the tools or the worker found for the user, in the conversation's context.
    private func reply(history: [ChatTurn], environment: EnvironmentContext, task: WorkRequest, performer: Prompts.Performer, outcome: ActorOutcome<WorkReport>, contextUse: ContextUse?) async throws -> ActorOutcome<Reply> {
        let report = outcome.value
        await announce(performer == .tools ? "replying from the tools' results" : "replying from the worker's report")
        let contextTokens = await contextTokens()
        let rendered = report.forReply(limit: TokenEstimate.bytes(forTokens: contextTokens * 7 / 20), changeAsked: task.mayChange)
        // A change was asked for and none happened (refused, blocked, failed): the reply must say so.
        let missingChange = task.mayChange && report.changes.isEmpty && report.commands.isEmpty ? report.problems : nil
        // The reply prompt keeps the 25 % output reserve: the report is fixed, the chat fills the rest.
        func prompt(_ history: [ChatTurn]) -> ModelRequest {
            Prompts.chatReply(message, history: history, memory: history.compactMap(\.found), task: task, performer: performer, report: rendered, environment: environment.lines, missingChange: missingChange)
        }
        let replyHistory = ChatContext.recent(history, fitting: ChatContext.promptBudget(contextTokens: contextTokens), in: prompt)
        let text: String
        var replyWarnings: [TaskWarning] = []
        do {
            text = try await answer(prompt(replyHistory))
        } catch let failure as TaskFailure {
            // The work is done even if the reply cannot be written: show the report itself rather than lose it.
            text = "I couldn't write a reply (\(failure.message)). This is what was found:\n" + report.forReply(limit: TokenEstimate.bytes(forTokens: contextTokens), changeAsked: task.mayChange)
            replyWarnings.append(TaskWarning("replyFailed", "The reply could not be generated; the report is shown instead: \(failure.message)"))
        }
        // What the chat keeps for later turns: the task and its compact report, never raw output. Memory is read by
        // the reply prompt (the human boundary), so it uses the labeled form the small model reads reliably.
        let remembered = "\(performer == .tools ? "Looked up" : "Asked worker"): \(task.goal.singleLine)\n" + report.forReply(limit: 600, changeAsked: task.mayChange)
        return ActorOutcome(
            value: Reply(text, memory: remembered, report: report, contextUse: contextUse),
            status: report.status.completion,
            warnings: outcome.warnings + replyWarnings,
            sources: (environment.sources + outcome.sources).deduplicated()
        )
    }
}
