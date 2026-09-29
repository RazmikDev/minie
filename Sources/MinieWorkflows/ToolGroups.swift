import Foundation

/// Minie's tools in families, with what each family is for. The `ToolsSelector` lists the worker's tools this way
/// in its pick (`tools.select`), the file tools are offered to every worker, and `list_tools` reports every family.
public enum ToolGroup: String, CaseIterable, Codable, Sendable, Hashable {
    /// Listing, reading, searching and inspecting files and folders.
    case files
    /// Date and time, this Mac, language and region.
    case system
    /// Command-line programs, Git among them (read-only ones run at once; the user approves the others).
    case commands
    /// Web pages at a known address (the user approves each site).
    case web
    /// Creating, moving, copying and editing files (the user approves each; only with change intent).
    case changes
    /// Minie itself: its tools and how they run in this session (`list_tools`; never offered to a worker).
    case minie

    /// The family's tools, as each tool declares its family: never a list kept by hand.
    var tools: [AgentTool] {
        AgentTool.allCases.filter { $0.family == self }
    }

    /// What the group is for, as the matcher reads it.
    var purpose: String {
        switch self {
        case .files: "looking at files and folders in or below the current folder (names, contents, sizes, dates)"
        case .system: "the date and time, date arithmetic, this Mac's hardware, language and region settings"
        case .commands: "running a command-line program: Git for the repository here (branch, changed files, diffs, commit history), a tool's version, a build or tests"
        case .web: "reading a web page or online document at a known address (URL), e.g. documentation or an article"
        case .changes: "creating files and folders, moving, copying or renaming them, replacing text in files and adding text at the end of a file"
        case .minie: "Minie itself: which tools it has and how each runs in this session"
        }
    }

    /// Words that name a tool or belong to a non-file group's vocabulary ("run_command", "Git", "date", "version"):
    /// they say how to answer, not what to search the files for, so the worker's orientation search skips them.
    private static let vocabulary: Set<String> = [
        "git", "commit", "commits", "branch", "branches", "diff", "diffs", "staged", "unstaged", "uncommitted",
        "history", "repo", "repository", "log", "changed", "changes", "modified", "merge", "author",
        "time", "date", "dates", "today", "tomorrow", "yesterday", "day", "days", "week", "weeks", "month", "months",
        "year", "clock", "weekday", "mac", "computer", "machine", "chip", "cpu", "processor", "memory", "ram", "battery",
        "macos", "locale", "language", "region", "currency", "units", "timezone",
        "run", "execute", "command", "commands", "install", "installed", "version", "versions", "build", "compile",
        "test", "tests", "terminal", "shell", "cli", "swift", "npm", "brew", "python", "node", "make", "xcodebuild",
        "web", "website", "websites", "webpage", "site", "url", "urls", "link", "links", "http", "https", "online",
        "internet", "article", "blog", "docs", "documentation", "page", "pages", "www",
    ]

    /// A few words for the chat's instructions, which every answer carries: the purpose is the selector's.
    var summary: String {
        switch self {
        case .files: "reading and searching files and folders"
        case .system: "the date and time, this Mac, language and region"
        case .commands: "command-line programs, Git among them"
        case .web: "reading web pages"
        case .changes: "creating, moving, copying and editing files"
        case .minie: "its own tools"
        }
    }

    static func isToolVocabulary(_ term: String) -> Bool {
        let word = term.lowercased()
        return AgentTool(rawValue: word) != nil || vocabulary.contains(word)
    }
}

extension AgentTool {
    /// The tools a worker is offered for `request`: the selector's pick plus the file tools (every task may need to
    /// look around), or everything when nothing was picked. File-changing tools only with change intent. Order
    /// follows the declaration, so prompts stay stable.
    static func offered(for request: WorkRequest) -> [AgentTool] {
        let base: Set<AgentTool> = request.tools.isEmpty ? Set(workerTools) : Set(request.tools).union(ToolGroup.files.tools)
        return workerTools.filter { base.contains($0) && (request.mayChange || !$0.changesFiles) }
    }
}
