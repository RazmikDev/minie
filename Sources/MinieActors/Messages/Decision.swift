import Foundation
import MinieCore

/// Chat → thinker: the message (the session request) with what the chat knows: the conversation it keeps and the
/// environment facts its reply sees. A one-time request sends the conversation empty.
public struct ThinkRequest: Codable, Sendable, Hashable {
    /// The chat's whole conversation, oldest first. The thinker reads as much of it as fits, newest turns first: a
    /// correction ("but Tuesday is today") means something only against what came before.
    @Default public var history: [ChatTurn]
    /// Trusted facts about now, this Mac and this session, as the reply sees them (today's date, the dates the
    /// message names). Without them the thinker passed "yesterday" on unresolved, and a worker took today's commit
    /// for yesterday's.
    @Default public var environment: [String]

    public init(history: [ChatTurn] = [], environment: [String] = []) {
        self.history = history
        self.environment = environment
    }
}

extension ThinkRequest: ActorRequest {
    typealias Response = Decision
    static var recipient: TaskKind { ActorKind.thinker }
}

/// Thinker → chat: which of the three actions the chat takes for the message.
public struct Decision: Codable, Sendable, Hashable {
    /// The most read-only calls one `tools` decision carries: the thinker writes at most this many, and the chat
    /// runs at most this many.
    static let maxLookupCalls = 3

    public enum Kind: String, Codable, Sendable, CaseIterable, DefaultValue {
        /// The chat answers from the conversation, knowledge and environment facts; nothing is looked up or changed.
        case respond
        /// The chat runs a few read-only tool calls the thinker prepared (`calls`), then answers from their results.
        case tools
        /// The chat hands `work` to a worker, waits for its report and answers from it.
        case worker

        /// Used when a verdict omits `action`: a worker can always find out.
        public static var defaultValue: Kind { .worker }
    }

    public var kind: Kind
    /// What the tools path looks up (the self-contained task the calls serve).
    @Default public var goal: String
    /// For `tools`: vetted read-only calls, at most three.
    @Default public var calls: [ToolCall]
    /// For `worker`: the task.
    public var work: WorkRequest?
    /// Why, in a few words (for progress and diagnostics), e.g. "change request", "model: answer directly".
    public var reason: String
    /// How much of the window the chat took in the thinker's decision prompt.
    public var contextUse: ContextUse?

    public init(kind: Kind, goal: String = "", calls: [ToolCall] = [], work: WorkRequest? = nil, reason: String, contextUse: ContextUse? = nil) {
        self.kind = kind
        self.goal = goal
        self.calls = calls
        self.work = work
        self.reason = reason
        self.contextUse = contextUse
    }

    public static func respond(_ reason: String) -> Decision { Decision(kind: .respond, reason: reason) }
    public static func tools(_ calls: [ToolCall], goal: String, reason: String) -> Decision { Decision(kind: .tools, goal: goal, calls: calls, reason: reason) }
    public static func worker(_ work: WorkRequest, reason: String) -> Decision { Decision(kind: .worker, goal: work.goal, work: work, reason: reason) }
}
