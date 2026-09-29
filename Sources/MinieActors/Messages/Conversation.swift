import Foundation
import MinieCore

/// Interface → chat: the conversation so far. The new message is the session request itself; a one-time request is a
/// chat with an empty conversation.
public struct ChatRequest: Codable, Sendable {
    /// The whole chat, oldest first; assistant turns carry the results they were answered from.
    @Default public var history: [ChatTurn]

    public init(history: [ChatTurn] = []) {
        self.history = history
    }
}

/// One exchange of a conversation, as an interface keeps it and the actors read it.
public struct ChatTurn: Codable, Sendable, Hashable {
    public enum Role: String, Codable, Sendable { case user, assistant }
    public var role: Role
    public var text: String
    /// An assistant turn answered from a worker report (something on this Mac was actually looked at or changed).
    /// False for direct answers: those are the model's words only and never evidence that anything exists or was
    /// done, so the thinker is shown which is which.
    @Default public var checked: Bool
    /// For an assistant turn answered from tools or a worker: the compact results it was written from (a labeled
    /// `WorkReport` rendering, never raw output). It travels with its turn, so the chat is one list that yields
    /// oldest first.
    public var found: String?

    public init(role: Role, text: String, checked: Bool = false, found: String? = nil) {
        self.role = role
        self.text = text
        self.checked = checked
        self.found = found
    }

    /// What the turn costs in a prompt, results included.
    var tokens: Int { TokenEstimate.tokens(text) + (found.map(TokenEstimate.tokens) ?? 0) + 4 }
}

/// Root → interface: what a chat turn or a headless request produced. Only `reply` is for the user; `memory` is
/// the compact results the reply's turn keeps for later turns; `report` is the worker's, for machine-readable
/// output; `contextUse` is how much of the model's window the chat took this turn.
public struct Reply: Codable, Sendable, Hashable {
    public var reply: String
    public var memory: String?
    public var report: WorkReport?
    public var contextUse: ContextUse?

    public init(_ reply: String, memory: String? = nil, report: WorkReport? = nil, contextUse: ContextUse? = nil) {
        self.reply = reply
        self.memory = memory
        self.report = report
        self.contextUse = contextUse
    }

    /// The task's structured value.
    var value: ResultValue {
        .structured((try? JSONValue.encode(self)) ?? ["reply": .string(reply)])
    }
}

/// The chat's context: the thinker's decision prompt (instructions, facts, the chat as far as it fits, the message)
/// against the model's window. It is the one prompt that reads the whole chat; once the chat outgrows it, it stays
/// full and each new turn pushes the oldest out.
public struct ContextUse: Codable, Sendable, Hashable {
    public var tokens: Int
    public var window: Int
    /// True when `tokens` is Minie's own estimate, the one the chat is fitted with.
    public var estimated: Bool
    /// Older turns were left out to fit.
    public var isFull: Bool

    public init(tokens: Int, window: Int, estimated: Bool = false, isFull: Bool = false) {
        self.tokens = tokens
        self.window = window
        self.estimated = estimated
        self.isFull = isFull
    }

    /// The estimate for `request`, the prompt the chat was fitted into.
    init(_ request: ModelRequest, window: Int, isFull: Bool) {
        self.init(tokens: request.tokens, window: window, estimated: true, isFull: isFull)
    }

    /// Share of the window in use, 0…1.
    public var fraction: Double { window > 0 ? Double(tokens) / Double(window) : 0 }
}
