import Foundation
import MinieCore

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
    public func input() -> ChatHandler.Input {
        ChatHandler.Input(history: history)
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
