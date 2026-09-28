import Foundation
import MinieCore
import MinieTools

/// The thinker (spec §12: intent classifier + planner), model-backed like the worker and the chat agent. It reads
/// the message, the root's compact conversation and memory, and one deterministic listing of the current folder,
/// and returns a typed `Decision`: respond now, a quick lookup (up to three read-only calls it chose itself), or
/// delegate to the worker with a self-contained goal. Deterministic rules settle the cheap cases (greetings,
/// session questions, acknowledgements) without a generation; everything that may concern this Mac costs one
/// guided decision (`think.decide`). It has no tools of its own.
public struct ThinkHandler: TaskHandler {
    public let kind = WorkflowKind.think
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let input = (try? context.task.input.decode(ThinkRequest.self)) ?? ThinkRequest()
        let decision = await Thinker.decide(context, request: input)
        return .completed(.structured(try JSONValue.encode(decision)))
    }
}

enum Thinker {
    static func decide(_ context: TaskContext, request: ThinkRequest) async -> Decision {
        let message = context.request.text
        let mayChange = RoutingRules.asksForChange(message)
        if request.forceAct {
            await context.progress("Thinker: acting as asked (--agent)", kind: .agent)
            return .delegate(WorkRequest(goal: message, mayChange: mayChange), reason: "forced")
        }
        // Questions about Minie's own session are answered from the constants, without tools.
        if RoutingRules.asksAboutSession(message) { return .respond("session question") }

        let signal = RoutingRules.signal(in: message)
        let namesIdentifiers = SearchTerms.extract(message).contains { $0.isFileName || $0.text.contains(where: \.isUppercase) }
        // Work happened in this conversation, or a recent message was about files: a follow-up may continue it
        // ("not the count, but the size"), so the model decides even without file wording.
        let workedBefore = !request.memory.isEmpty || request.history.suffix(Prompts.recentTurns).contains { $0.role == .user && RoutingRules.signal(in: $0.text) != .none }

        // Nothing points at this Mac: no file wording, no identifiers, nothing to follow up on.
        if signal == .none, !namesIdentifiers, !workedBefore { return .respond("no file wording") }
        if signal == .none, !namesIdentifiers, RoutingRules.isAcknowledgement(message) { return .respond("acknowledgement") }
        // Bare identifiers ("What is SwiftUI?") in a fresh conversation: the worker checks deterministically
        // whether this folder defines them before anything else is spent.
        if signal == .none, !workedBefore {
            return .delegate(WorkRequest(goal: message, mayChange: mayChange, requireMatches: true), reason: "names an identifier; the worker checks whether this folder defines it")
        }

        // The model decides when the budget can pay for its decision plus a worker round and the reply.
        if await context.remainingBudget().generations >= 4, let decision = await consult(context, request: request, message: message, mayChange: mayChange) {
            return decision
        }
        // Tight budget (Instant) or no usable decision: the deterministic rules alone.
        switch signal {
        case .strong, .weak:
            await context.progress("Thinker: file wording, delegating", kind: .agent)
            return .delegate(WorkRequest(goal: message, mayChange: mayChange), reason: "file wording")
        case .none:
            return .respond("follow-up without file wording")
        }
    }

    /// One guided generation. Its `goal` is the worker's self-contained task, written from the conversation.
    /// Quick lookups are limited to read-only tools; a request for changes always goes to the worker, whose
    /// approvals and ordering handle them.
    static func consult(_ context: TaskContext, request: ThinkRequest, message: String, mayChange: Bool) async -> Decision? {
        // What "here" contains (one deterministic read inside the workspace), so "which class handles retries?"
        // inside a Swift package is recognized as a question about this code.
        let listing = try? await context.invoke(ListDirectoryTool(), .init(path: context.workingDirectory, limit: 30))
        let entries = listing?.value.entries.map(\.displayName) ?? []
        let prompt = Prompts.decide(message, history: request.history, memory: request.memory, workingDirectory: context.workingDirectory, entries: entries, constants: context.constants)
        guard let raw = try? await context.generateStructured(prompt, schema: ThinkerVerdict.schema),
              let verdict = try? raw.decode(ThinkerVerdict.self) else { return nil }

        if !verdict.thoughtText.isEmpty { await context.progress(verdict.thoughtText, kind: .thought) }
        let goal = verdict.goal.trimmed.isEmpty ? message : verdict.goal.trimmed
        // The user's own words travel along, so a lossy rewrite cannot drop the actual question.
        let workContext = goal == message ? [] : ["The user wrote: \(message.singleLine)"]

        switch verdict.action {
        case .respond:
            await context.progress("Thinker: answering from the conversation", kind: .agent)
            return .respond("model: answer directly")
        case .quick where !mayChange && !verdict.quickCalls.isEmpty:
            await context.progress("Thinker: quick lookup", kind: .agent)
            return .quick(WorkRequest(goal: goal, context: workContext, mode: .quick, calls: verdict.quickCalls), reason: "model: quick lookup")
        case .quick, .delegate:
            await context.progress("Thinker: delegating to the worker", kind: .agent)
            return .delegate(WorkRequest(goal: goal, context: workContext, mayChange: mayChange), reason: "model: needs the worker")
        }
    }
}
