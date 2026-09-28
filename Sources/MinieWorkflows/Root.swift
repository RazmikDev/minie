import Foundation
import MinieCore

/// What both roots share (ADR-0006): the request-length guard, the environment facts, and the thinker → worker
/// path. The chat agent adds conversation handling on top; the headless root shows the worker's report as is.
struct RootTurn {
    let context: TaskContext
    let message: String
    let contextTokens: Int
    let environment: EnvironmentContext

    /// Reserve 25 % of the window for output; what remains is the prompt budget.
    var promptBudget: Int { Self.promptBudget(contextTokens: contextTokens) }

    static func promptBudget(contextTokens: Int) -> Int { contextTokens * 3 / 4 }

    static func requestTokens(_ message: String) -> Int {
        TokenEstimate.tokens(message) + TokenEstimate.tokens(Prompts.assistantInstructions)
    }

    /// Fails with `contextTooLarge` before any generation when the message alone overflows the prompt budget.
    init(_ context: TaskContext, contextTokens: Int, history: [ChatTurn]) async throws {
        self.context = context
        self.contextTokens = contextTokens
        message = context.request.text
        let requestTokens = Self.requestTokens(message)
        let promptBudget = Self.promptBudget(contextTokens: contextTokens)
        guard requestTokens < promptBudget else {
            throw TaskFailure(.contextTooLarge, "The request is too long for the local model (about \(requestTokens) tokens, limit \(promptBudget)).")
        }
        environment = await EnvironmentContext.gather(context, message: message, history: history)
    }

    /// Asks the thinker and, when it chooses actions, runs the worker. Nil when the answer should come from the
    /// conversation alone: a `respond` decision, or a worker that found the request does not concern this folder.
    func work(history: [ChatTurn], memory: [String], forceAct: Bool) async throws -> (request: WorkRequest, outcome: WorkOutcome)? {
        let decision = try await Delegation.think(context, ThinkRequest(history: history, memory: memory, forceAct: forceAct))
        guard decision.kind != .respond, let request = decision.work else { return nil }
        let outcome = try await Delegation.work(context, request)
        guard outcome.report.status != .notApplicable else { return nil }
        return (request, outcome)
    }

    /// A direct answer from the conversation, knowledge and environment facts, streamed to the user.
    func respond(history: [ChatTurn]) async throws -> String {
        try await context.generateText(Prompts.respond(message, history: history, environment: environment.lines), streamToUser: true)
    }
}
