import Foundation
import MinieCore
import MinieTools

/// The task kinds this module handles. Roots (`chat`, `respond`) delegate to `think` and `worker`; the worker
/// spawns `worker.extract` subagents; the rest are deterministic commands and single-purpose model tasks.
public enum WorkflowKind {
    /// Headless root for `minie "request"`: thinker → direct answer or worker report.
    public static let respond: TaskKind = "respond"
    /// Chat agent: one conversation turn (`ChatHandler.Input` → `Reply`).
    public static let chat: TaskKind = "chat"
    /// Thinker: decides whether a message needs actions on this Mac and what the worker's task is.
    public static let think: TaskKind = "think"
    /// Worker agent: runs a `WorkRequest`, returns a `WorkReport`.
    public static let worker: TaskKind = "worker"
    /// Extraction subagent: condenses one large output into facts (`ExtractRequest` → `Extract`).
    public static let extract: TaskKind = "worker.extract"

    public static let summarize: TaskKind = "summarize"
    public static let summarizeChunk: TaskKind = "summarize.chunk"
    public static let listFiles: TaskKind = "files.list"
    public static let searchFiles: TaskKind = "files.search"
    public static let fileInfo: TaskKind = "files.info"
    public static let replaceText: TaskKind = "text.replace"
    public static let gitStatus: TaskKind = "git.status"
    public static let review: TaskKind = "review"
    public static let reviewDiff: TaskKind = "review.diff"
    public static let exec: TaskKind = "exec"
}

/// Every handler the runtime ships with.
public enum Workflows {
    public static func handlers() -> [any TaskHandler] {
        [
            ChatHandler(), RespondHandler(), ThinkHandler(), WorkerHandler(), ExtractHandler(),
            SummarizeHandler(), SummarizeChunkHandler(),
            ToolHandler(WorkflowKind.listFiles, ListDirectoryTool()),
            ToolHandler(WorkflowKind.searchFiles, SearchFilesTool()) { $0.incomplete ? .partial : .completed },
            ToolHandler(WorkflowKind.fileInfo, FileInfoTool()),
            ReplaceTextHandler(),
            GitStatusHandler(), ReviewHandler(), ReviewDiffHandler(), ExecHandler(),
        ]
    }
}
