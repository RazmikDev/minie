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

/// Every actor the runtime ships with, as the dispatcher's task handlers.
public enum Actors {
    public static func handlers() -> [any TaskHandler] {
        [ChatHandler(), ThinkHandler(), ToolsSelectHandler(), WorkerHandler(), ExtractHandler()]
    }
}
