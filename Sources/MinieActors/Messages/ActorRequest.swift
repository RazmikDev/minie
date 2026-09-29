import Foundation
import MinieCore

/// A request one actor sends another through the dispatcher. It names the actor that receives it and the response
/// that answers it, so a delegation cannot pair the wrong actor, input and output, and an actor never needs to know
/// the class of the actor it asks: actors meet only through these messages.
protocol ActorRequest: Codable, Sendable {
    associatedtype Response: Codable & Sendable
    /// The task kind of the actor that receives the request.
    static var recipient: TaskKind { get }
}

extension TaskSpec {
    /// A child task that delivers `request` to the actor that receives it.
    init<Request: ActorRequest>(_ request: Request, key: String, title: String) {
        // These requests are plain values; encoding them cannot fail, and a failed decode would name what is missing.
        self.init(key: key, kind: Request.recipient, title: title, input: (try? JSONValue.encode(request)) ?? .null)
    }
}
