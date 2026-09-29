import Foundation

/// The thinker's deterministic rules (spec §7.3, §12): lexical signals that settle cheap cases without a
/// generation and tell the worker whether changes were asked for. Only the current message counts; follow-ups
/// that depend on earlier turns reach the model, which sees the conversation.
enum RoutingRules {
    enum Signal { case none, weak, strong }

    /// Words that almost always mean the request is about files, folders or the repository here.
    static let strongFileTerms: Set<String> = [
        "file", "files", "folder", "folders", "directory", "directories", "dir", "path", "paths", "readme",
        "downloads", "desktop", "documents", "repo", "repository", "codebase", "subfolder", "subfolders",
        "filename", "filenames",
        // Repository questions.
        "git", "commit", "commits", "branch", "branches", "diff", "staged", "unstaged", "uncommitted",
        // File changes.
        "rename", "mkdir",
    ]

    /// Words that may be about this folder or this Mac, or may be general knowledge ("what is a class?",
    /// "create a haiku"). Alone they are only a hint: the thinker asks the model before paying for the loop.
    static let weakFileTerms: Set<String> = [
        "project", "source", "sources", "contents", "extension",
        // Code-structure questions about the current project.
        "class", "classes", "struct", "structs", "function", "functions", "method", "methods", "defined", "defines",
        "implemented", "implementation", "declared", "declares", "module", "modules",
        // Command-line and build questions ("how do I run the tests?").
        "command", "commands", "terminal", "shell", "cli", "installed", "test", "tests", "build", "compile", "package", "dependencies",
        // File changes.
        "create", "move", "copy",
    ]

    private static let fileExtensionPattern = #"\b[\w-]+\.(swift|md|txt|json|ya?ml|toml|py|js|ts|tsx|jsx|pdf|csv|log|plist|sh|zsh|c|h|m|mm|cpp|hpp|rs|go|java|kt|rb|php|html|css|xml|sql|ini|conf|env)\b"#

    /// How strongly the wording points at files, folders or the repository: paths and file names are certain,
    /// strong terms nearly so, weak terms only a hint.
    static func signal(in request: String) -> Signal {
        if namesPathOrFile(request) { return .strong }
        let words = lowercasedWords(request)
        if words.contains(where: { strongFileTerms.contains($0) }) { return .strong }
        return words.contains(where: { weakFileTerms.contains($0) }) ? .weak : .none
    }

    /// A path ("~/Downloads", "./Sources") or a file name with a known extension ("Package.swift").
    static func namesPathOrFile(_ request: String) -> Bool {
        request.contains("~/") || request.range(of: #"(^|\s)\.{0,2}/[\w.-]+"#, options: .regularExpression) != nil
            || request.range(of: fileExtensionPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A web address ("https://example.com/page", "www.example.com").
    static func namesWebAddress(_ request: String) -> Bool {
        request.range(of: #"(?i)\bhttps?://[^\s]+|\bwww\.[a-z0-9-]+\.[a-z]{2,}"#, options: .regularExpression) != nil
    }

    static let acknowledgements: Set<String> = [
        "thanks", "thank", "you", "ok", "okay", "great", "cool", "nice", "good", "perfect", "awesome", "fine", "sure",
        "yes", "yep", "bye", "got", "it", "that", "helps", "helped", "all", "a", "lot", "very", "much", "so",
    ]

    /// "thanks, great", "ok got it": nothing to act on, even right after work.
    static func isAcknowledgement(_ message: String) -> Bool {
        let words = lowercasedWords(message)
        return !words.isEmpty && words.count <= 5 && words.allSatisfy { acknowledgements.contains($0) }
    }

    static let sessionPatterns = [
        #"\bwhen did (you|minie|this (session|chat)) (start|begin|launch)"#,
        #"\bhow long (have|has) (you|minie|this (session|chat)) been (running|open|up|going)"#,
        #"\b(which|what) (folder|directory) (are you|is minie) (in|working in|running in|using)"#,
        #"\bwhere (are you|is minie) (working|running)"#,
        #"\b(your|minie's) (working (folder|directory)|start(ing)? time|uptime)"#,
        #"\bwhat version (are you|of minie)"#,
    ]

    /// Questions about this Minie session itself (start time, running time, working folder, version).
    static func asksAboutSession(_ message: String) -> Bool {
        let text = message.lowercased()
        return sessionPatterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    /// Words that ask about a folder's contents, so the worker's orientation listing belongs in its report.
    private static let listingTerms: Set<String> = ["list", "listing", "folder", "folders", "directory", "directories", "contents", "inside", "contains", "items", "everything", "here", "see"]

    static func asksForListing(_ goal: String) -> Bool {
        lowercasedWords(goal).contains { listingTerms.contains($0) }
    }

    static let changeVerbs: Set<String> = [
        "create", "make", "write", "save", "move", "rename", "copy", "replace", "change", "edit", "update",
        "add", "run", "execute", "build", "install", "mkdir", "put", "archive", "organize", "organise",
    ]

    static let questionWords: Set<String> = [
        "what", "how", "why", "which", "where", "who", "when", "is", "are", "does", "do", "did", "should", "has", "have",
    ]

    private static let modalVerbs: Set<String> = ["can", "could", "would", "will"]

    /// Whether the message uses a change verb at all, in any form of sentence. "Sum up the changes in the repo"
    /// does not: "changes" there is a noun.
    static func mentionsChangeVerb(_ message: String) -> Bool {
        lowercasedWords(message).contains { changeVerbs.contains($0) }
    }

    /// Whether the user asked for changes; the worker is told not to change anything otherwise. A question that
    /// merely mentions a change verb ("what does the build do?", "how do I run tests?") is not such a request,
    /// unless it is a polite imperative ("can you create …", "could you rename …").
    static func asksForChange(_ message: String) -> Bool {
        let words = lowercasedWords(message)
        guard words.contains(where: { changeVerbs.contains($0) }), let first = words.first else { return false }
        if modalVerbs.contains(first) { return words.dropFirst().first == "you" }
        return !questionWords.contains(first)
    }

    private static func lowercasedWords(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
    }
}
