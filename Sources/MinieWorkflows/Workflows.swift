import Foundation
import MinieCore

/// The task kinds this module handles. The chat delegates to `think` and `worker`; the thinker and workers ask
/// `tools.select`; workers spawn sub-workers and `worker.extract` subagents.
public enum WorkflowKind {
    /// Chat agent: one conversation turn (`ChatHandler.Input` → `Reply`). Every natural-language request starts
    /// here, interactive or headless.
    public static let chat: TaskKind = "chat"
    /// Thinker: decides the chat's action for a message (`ThinkRequest` → `Decision`).
    public static let think: TaskKind = "think"
    /// ToolsSelector: tool names for a query (`ToolSelectRequest` → `ToolSelection`).
    public static let selectTools: TaskKind = "tools.select"
    /// Worker agent: runs a `WorkRequest`, returns a `WorkReport`.
    public static let worker: TaskKind = "worker"
    /// Extraction subagent: condenses one large output into facts (`ExtractRequest` → `Extract`).
    public static let extract: TaskKind = "worker.extract"
}

/// Every handler the runtime ships with.
public enum Workflows {
    public static func handlers() -> [any TaskHandler] {
        [ChatHandler(), ThinkHandler(), ToolsSelectHandler(), WorkerHandler(), ExtractHandler()]
    }
}
