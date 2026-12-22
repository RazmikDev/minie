import Foundation
import MinieCore

/// Chat → thinker: the message (the session request) with what the chat knows: the conversation it keeps and the
/// environment facts its reply sees. A one-time request sends the conversation empty.
struct ThinkRequest: Codable, Sendable, Hashable {
    /// The chat's whole conversation, oldest first. The thinker reads as much of it as fits, newest turns first: a
    /// correction ("but Tuesday is today") means something only against what came before.
    @Default var history: [ChatTurn]
    /// Trusted facts about now, this Mac and this session, as the reply sees them (today's date, the dates the
    /// message names). Without them the thinker passed "yesterday" on unresolved, and a worker took today's commit
    /// for yesterday's.
    @Default var environment: [String]

    init(history: [ChatTurn] = [], environment: [String] = []) {
        self.history = history
        self.environment = environment
    }
}

extension ThinkRequest: ActorRequest {
    typealias Response = Decision
    static var recipient: TaskKind { ActorKind.thinker }
}

/// Thinker → chat: which of the three actions the chat takes for the message.
struct Decision: Codable, Sendable, Hashable {
    /// The most read-only calls one `tools` decision carries: the thinker writes at most this many, and the chat
    /// runs at most this many.
    static let maxLookupCalls = 3

    enum Kind: String, Codable, Sendable, CaseIterable, DefaultValue {
        /// The chat answers from the conversation, knowledge and environment facts; nothing is looked up or changed.
        case respond
        /// The chat runs a few read-only tool calls the thinker prepared (`calls`), then answers from their results.
        case tools
        /// The chat hands `work` to a worker, waits for its report and answers from it.
        case worker

        /// Used when a verdict omits `action`: a worker can always find out.
        static var defaultValue: Kind { .worker }

        var label: String {
            switch self {
            case .respond: "Reply"
            case .tools: "Lookup"
            case .worker: "Worker"
            }
        }
    }

    var kind: Kind
    /// The planner produced placeholder text. Keep the fallback prompt conversational.
    @Default var plainReply = false
    /// What the tools path looks up (the self-contained task the calls serve).
    @Default var goal: String
    /// For `tools`: vetted read-only calls, at most three.
    @Default var calls: [ToolCall]
    /// A complete literal file search can keep the tool's structured result all the way to the reply.
    var fileLookup: FileLookup?
    /// For `worker`: the task.
    var work: WorkRequest?
    /// Why, in a few words (for progress and diagnostics), e.g. "change request", "model: answer directly".
    var reason: String

    /// Describe only what the harness can establish about this decision.
    var routeReason: String {
        if fileLookup != nil { return "The request gives an exact search pattern." }
        switch kind {
        case .respond:
            return reason == "model: answer directly" ? "The model chose to reply from context." : reason
        case .tools:
            return calls.count == 1 ? "One read-only call fits." : "\(calls.count) read-only calls fit."
        case .worker:
            if work?.mayChange == true { return "Only a worker can make changes." }
            return reason == "no lookup fits" ? "No read-only lookup fit." : "The model delegated the task."
        }
    }
    /// How much of the window the chat took in the thinker's decision prompt.
    var contextUse: ContextUse?

    init(kind: Kind, goal: String = "", calls: [ToolCall] = [], work: WorkRequest? = nil, reason: String, contextUse: ContextUse? = nil) {
        self.kind = kind
        self.goal = goal
        self.calls = calls
        self.work = work
        self.reason = reason
        self.contextUse = contextUse
    }

    static func respond(_ reason: String) -> Decision { Decision(kind: .respond, reason: reason) }
    static func tools(_ calls: [ToolCall], goal: String, reason: String) -> Decision { Decision(kind: .tools, goal: goal, calls: calls, reason: reason) }
    static func worker(_ work: WorkRequest, reason: String) -> Decision { Decision(kind: .worker, goal: work.goal, work: work, reason: reason) }
}
