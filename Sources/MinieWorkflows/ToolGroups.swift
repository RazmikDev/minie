import Foundation

/// The worker's tools in families. The thinker's tool selection matches a task against each plausible group in
/// parallel (one small pick per group, `tools.pick`, inside the `ToolsSelector`), so no single prompt has to weigh
/// all the tools.
public enum ToolGroup: String, CaseIterable, Codable, Sendable, Hashable {
    /// Listing, reading, searching and inspecting files and folders.
    case files
    /// Repository status, diffs and history.
    case git
    /// Date and time, this Mac, language and region.
    case system
    /// Command-line programs (read-only ones run at once; the user approves the others).
    case commands
    /// Web pages at a known address (the user approves each site).
    case web
    /// Creating, moving, copying and editing files (the user approves each; only with change intent).
    case changes

    var tools: [AgentTool] {
        switch self {
        case .files: [.listDirectory, .readFile, .searchNames, .searchContents, .fileInfo]
        case .git: [.gitStatus, .gitDiff, .gitLog]
        case .system: [.currentTime, .resolveDates, .computerInfo, .localeInfo]
        case .commands: [.runCommand]
        case .web: [.fetchURL, .openPage]
        case .changes: [.createFile, .createFolder, .moveItem, .copyItem, .replaceText, .appendText]
        }
    }

    /// What the group is for, as the matcher reads it.
    var purpose: String {
        switch self {
        case .files: "looking at files and folders in or below the current folder (names, contents, sizes, dates)"
        case .git: "the Git repository here: branch, changed files, diffs, commit history"
        case .system: "the date and time, date arithmetic, this Mac's hardware, language and region settings"
        case .commands: "running a command-line program, e.g. to check a tool's version, build or run tests"
        case .web: "reading a web page or online document at a known address (URL), e.g. documentation or an article"
        case .changes: "creating files and folders, moving, copying or renaming them, replacing text in files and adding text at the end of a file"
        }
    }

    /// Groups whose tools only read locally without approval, so they may serve the chat's tools path.
    var isReadOnly: Bool { self != .commands && self != .changes && self != .web }

    static func of(_ tool: AgentTool) -> ToolGroup {
        allCases.first { $0.tools.contains(tool) } ?? .files
    }

    // MARK: Which groups are worth a matcher

    private static let gitTerms: Set<String> = [
        "git", "commit", "commits", "branch", "branches", "diff", "diffs", "staged", "unstaged", "uncommitted",
        "history", "repo", "repository", "log", "changed", "changes", "modified", "merge", "author",
    ]
    private static let systemTerms: Set<String> = [
        "time", "date", "dates", "today", "tomorrow", "yesterday", "day", "days", "week", "weeks", "month", "months",
        "year", "clock", "weekday", "mac", "computer", "machine", "chip", "cpu", "processor", "memory", "ram", "battery",
        "macos", "locale", "language", "region", "currency", "units", "timezone",
    ]
    private static let commandTerms: Set<String> = [
        "run", "execute", "command", "commands", "install", "installed", "version", "versions", "build", "compile",
        "test", "tests", "terminal", "shell", "cli", "swift", "npm", "brew", "python", "node", "make", "xcodebuild",
    ]

    private static let webTerms: Set<String> = [
        "web", "website", "websites", "webpage", "site", "url", "urls", "link", "links", "http", "https", "online",
        "internet", "article", "blog", "docs", "documentation", "page", "pages", "www",
    ]

    /// The non-file groups the text's own words point at ("changes in the repo" → git).
    static func namedGroups(in text: String) -> Set<ToolGroup> {
        let words = Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        var groups: Set<ToolGroup> = []
        if !words.isDisjoint(with: gitTerms) { groups.insert(.git) }
        if !words.isDisjoint(with: systemTerms) { groups.insert(.system) }
        if !words.isDisjoint(with: commandTerms) { groups.insert(.commands) }
        return groups
    }

    /// A word that names a tool or belongs to a non-file group's vocabulary ("git_status", "Git", "date", "version"):
    /// it says how to answer, not what to search the files for.
    static func isToolVocabulary(_ term: String) -> Bool {
        let word = term.lowercased()
        return AgentTool(rawValue: word) != nil || gitTerms.contains(word) || systemTerms.contains(word) || commandTerms.contains(word) || webTerms.contains(word)
    }

    /// The groups a task plausibly needs, cheapest signal first: each costs a matcher generation, so only groups
    /// the wording points at are consulted. Files are consulted whenever the task mentions files or nothing else
    /// matched; changes only with change intent; commands and changes never for a quick (read-only) lookup.
    static func candidates(for task: String, mayChange: Bool, readOnly: Bool) -> [ToolGroup] {
        let words = Set(task.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        var groups: [ToolGroup] = []
        if !words.isDisjoint(with: gitTerms) { groups.append(.git) }
        if !words.isDisjoint(with: systemTerms) { groups.append(.system) }
        if !readOnly, !words.isDisjoint(with: commandTerms) { groups.append(.commands) }
        if !readOnly, !words.isDisjoint(with: webTerms) || RoutingRules.namesWebAddress(task) { groups.append(.web) }
        if !readOnly, mayChange { groups.append(.changes) }
        // File wording that no other group explains: "branch" is Git's, "installed" is a command's.
        let fileWords = words.intersection(RoutingRules.strongFileTerms.union(RoutingRules.weakFileTerms)).subtracting(gitTerms).subtracting(commandTerms)
        if RoutingRules.namesPathOrFile(task) || !fileWords.isEmpty || groups.isEmpty || mayChange {
            groups.insert(.files, at: 0)
        }
        return groups
    }
}

extension AgentTool {
    /// The tools a worker is offered for `request`: the groups the thinker's matchers found fitting plus the file
    /// tools (every task may need to look around), or everything when nothing was matched. File-changing tools
    /// only with change intent. Order follows the declaration, so prompts stay stable.
    static func offered(for request: WorkRequest) -> [AgentTool] {
        let base: Set<AgentTool> = request.tools.isEmpty ? Set(allCases) : Set(request.tools).union(ToolGroup.files.tools)
        return allCases.filter { base.contains($0) && (request.mayChange || !$0.changesFiles) }
    }
}
