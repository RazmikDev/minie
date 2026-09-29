import Foundation
import MinieCore

/// The task kind of each actor. The chat delegates to the thinker and the worker; the worker asks the tools
/// selector and starts sub-workers and extractors. The strings are wire identifiers, kept as they were.
public enum ActorKind {
    /// The chat: one conversation turn (`ChatRequest` → `Reply`). Every natural-language request starts
    /// here, interactive or headless.
    public static let chat: TaskKind = "chat"
    /// The thinker: decides the chat's action for a message (`ThinkRequest` → `Decision`).
    public static let thinker: TaskKind = "think"
    /// The tools selector: tool names for a query (`ToolSelectRequest` → `ToolSelection`).
    public static let toolsSelector: TaskKind = "tools.select"
    /// The worker: runs a `WorkRequest`, returns a `WorkReport`.
    public static let worker: TaskKind = "worker"
    /// The extractor: condenses one large output into facts (`ExtractRequest` → `Extract`).
    public static let extractor: TaskKind = "worker.extract"
}

/// Every actor the runtime ships with. The handlers and the trace's names are derived from each actor's own
/// declaration, so a new actor is registered here once and nowhere else.
public enum Actors {
    /// In the order a turn meets them.
    static let all: [any TaskActor.Type] = [ChatActor.self, ThinkerActor.self, ToolsSelectorActor.self, WorkerActor.self, ExtractorActor.self]

    /// The dispatcher's task handler for each actor.
    public static func handlers() -> [any TaskHandler] {
        all.map { handler(for: $0) }
    }

    /// How the trace names the actor of a task of `kind` that the actor named `parent` started; nil for a kind no
    /// actor handles.
    public static func traceName(of kind: TaskKind, under parent: String?) -> ActorName? {
        all.first { $0.kind == kind }?.traceName(under: parent)
    }

    private static func handler<Role: TaskActor>(for role: Role.Type) -> any TaskHandler {
        ActorHandler<Role>()
    }
}
