import Foundation
import MinieCore
import MinieTools

/// The task kinds this module handles. The chat delegates to `think` and `worker`; the thinker and workers ask
/// `tools.select`; workers spawn sub-workers and `worker.extract` subagents; the rest are deterministic commands
/// and single-purpose model tasks.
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
    public static let shell: TaskKind = "shell"
    public static let fetch: TaskKind = "web.fetch"
    public static let browse: TaskKind = "web.browser"
}

/// Every handler the runtime ships with.
public enum Workflows {
    public static func handlers() -> [any TaskHandler] {
        [
            ChatHandler(), ThinkHandler(), ToolsSelectHandler(), WorkerHandler(), ExtractHandler(),
            SummarizeHandler(), SummarizeChunkHandler(),
            ToolHandler(WorkflowKind.listFiles, ListDirectoryTool()),
            ToolHandler(WorkflowKind.searchFiles, SearchFilesTool()) { $0.incomplete ? .partial : .completed },
            ToolHandler(WorkflowKind.fileInfo, FileInfoTool()),
            ReplaceTextHandler(),
            GitStatusHandler(), ReviewHandler(), ReviewDiffHandler(), ExecHandler(), ShellHandler(),
            ToolHandler(WorkflowKind.fetch, FetchURLTool()),
            ToolHandler(WorkflowKind.browse, BrowserPageTool()),
        ]
    }
}
