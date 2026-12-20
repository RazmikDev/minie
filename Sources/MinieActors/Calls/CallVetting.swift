import Foundation
import MinieCore
import MinieTools

/// The deterministic gate every model-proposed tool call crosses before it runs or is shown to the thinker for
/// review: arguments complete, tool allowed for this task, search text that means something, paths that exist
/// (or, for new files, that do not), no change aimed at the current folder itself. The dispatcher's permission,
/// budget and approval gates still apply afterwards; this gate stops calls that could only fail or mislead.
struct CallVetting {
    let workingDirectory: String
    /// The tools this task may use (the chat's tools path: read-only; without change intent: no file changes).
    let allowed: Set<ActorTool>
    /// Folders calls may touch freely (the session's workspace roots, else the current folder).
    var roots: [String] = []
    /// What the user and the thinker asked for. A path outside the roots passes only when this names it ("my
    /// Downloads folder" → ~/Downloads), so a model cannot wander into the parent folder or the home folder.
    var request: String = ""
    /// The chat's tools path: nothing may need approval, so a command passes only if the classifier finds it
    /// read-only (`git log`, `ls`), never one the user would have to approve.
    var readOnly = false
    /// Only the user's message may name a file change outside the workspace. The worker's expanded
    /// request also contains model-authored goals and context, useful for lookups only.
    var originalMessage: String? = nil

    /// Search text that matches nearly everything and answers nothing ("search for files named file").
    private static let vagueQueries: Set<String> = [
        "file", "files", "folder", "folders", "directory", "directories", "name", "names", "text", "content",
        "contents", "type", "types", "kind", "tool", "tools", "something", "anything", "everything", "it", "this",
        "that", "here", "item", "items", "data", "info", "information",
    ]

    /// Tools a task may use at all: read-only paths (the chat's tools path) never mutate, and their commands must be
    /// read-only (`readOnly` vetting checks each); file changes need change intent.
    static func allowed(mayChange: Bool, readOnly: Bool) -> Set<ActorTool> {
        Set(ActorTool.allCases.filter { tool in
            if readOnly, tool.isMutating, tool != .runCommand { return false }
            return mayChange || !tool.changesFiles
        })
    }

    /// Whether the call is a command the classifier finds read-only: it changes nothing, so it needs neither
    /// approval nor its place in an ordered round.
    func isReadOnlyCommand(_ call: ToolCall) -> Bool {
        call.tool == .runCommand && (try? assessment(of: call).get())?.level == .readOnly
    }

    /// The call, cleaned up, or why it may not run.
    func vet(_ call: ToolCall) -> Result<ToolCall, Rejection> {
        guard var call = call.validated() else { return .failure(Rejection(call, "\(call.tool.rawValue) is missing an argument it needs")) }
        guard allowed.contains(call.tool) else { return .failure(Rejection(call, "\(call.tool.rawValue) is not available for this task")) }

        switch call.tool {
        case .searchNames, .searchContents:
            let query = call.query.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
            if query.isEmpty { return .failure(Rejection(call, "a search needs search text")) }
            if Self.vagueQueries.contains(query) || ActorTool(rawValue: query) != nil {
                return .failure(Rejection(call, "\(call.query.debugDescription) is not something to search for; name what to find"))
            }
        case .createFile, .createFolder:
            if let reason = newItemProblem(call.path, isFolder: call.tool == .createFolder) { return .failure(Rejection(call, reason)) }
        case .moveItem, .copyItem:
            // An existing folder is a valid destination ("move a.txt into archive"); an existing file is not.
            if let reason = newItemProblem(call.destination, isFolder: false, label: "destination", intoFolderAllowed: true) { return .failure(Rejection(call, reason)) }
        case .replaceText:
            if call.query == call.content { return .failure(Rejection(call, "the replacement is the same as the text to find")) }
        case .runCommand:
            if call.gitSubcommand != nil { call.command = Self.gitDaysFromMidnight(call.command) }
            if let reason = commandProblem(call) { return .failure(Rejection(call, reason)) }
        case .fetchURL, .openPage:
            do { _ = try WebAddress.parse(call.query) } catch { return .failure(Rejection(call, error.message.trimmingCharacters(in: CharacterSet(charactersIn: ".")))) }
        default:
            break
        }

        // Existing mutation targets must resolve exactly. Only lookups and commands can repair a path.
        let needsExisting = call.tool.takesPath && call.tool != .createFile && call.tool != .createFolder
        var touched: [String] = []
        if needsExisting && call.tool.changesFiles {
            do {
                touched.append(try ToolRunner.existingMutationPath(call.path, workingDirectory: workingDirectory, roots: roots))
            } catch {
                return .failure(Rejection(call, error.message))
            }
        } else if needsExisting {
            guard let (resolved, _) = try? ToolRunner.resolve(call.path, workingDirectory: workingDirectory) else {
                return .failure(Rejection(call, "\(call.path) does not exist"))
            }
            // Folder tools named with a file use its folder: a command runs in a folder (Git started in a file when a
            // status was asked for "./minie-spec.md"), and listing or searching a file failed with "is not a folder".
            touched.append(call.tool.takesFolder ? ToolRunner.folder(of: resolved) : resolved)
        } else if call.tool.takesPath {
            touched.append(CanonicalPath.resolved(call.path, relativeTo: workingDirectory))
        }
        if call.tool == .moveItem || call.tool == .copyItem {
            touched.append(CanonicalPath.resolved(call.destination, relativeTo: workingDirectory))
        }
        for (index, outside) in touched.enumerated() where !isInsideRoots(outside) {
            let named = call.tool.changesFiles
                ? namesMutationPath(outside, proposed: index == 0 ? call.path : call.destination)
                : isNamed(outside)
            if !named { return .failure(Rejection(call, "\(outside) is outside the current folder and the request does not name it")) }
        }
        // One spelling per place ("./minie-spec.md" for "minie-spec.md" and its absolute path), so the same call
        // is recognized as a repeat however the model wrote it.
        if call.tool.takesPath, let first = touched.first { call.path = ToolRunner.relative(first, to: workingDirectory) }
        if call.tool == .moveItem || call.tool == .copyItem, touched.count > 1 { call.destination = ToolRunner.relative(touched[1], to: workingDirectory) }
        return .success(call)
    }

    /// What the command classifier finds wrong with a command before anyone is asked: a program that is not
    /// installed, a command Minie never runs (prohibited), one that is not read-only on a read-only path, or a path
    /// outside the roots the request does not name.
    private func commandProblem(_ call: ToolCall) -> String? {
        let reading: CommandAssessment
        switch assessment(of: call) {
        case .success(let found): reading = found
        case .failure(let rejection): return rejection.reason
        }
        if reading.level == .prohibited {
            return "it \(reading.reasons.first ?? "is not allowed"), which Minie never does"
        }
        if readOnly, reading.level != .readOnly {
            return "only read-only commands run in a quick lookup, and this one \(reading.reasons.first ?? "may change something")"
        }
        if let outside = reading.effects.paths.first(where: { !isInsideRoots($0) && !isNamed($0) }) {
            return "it touches \(outside), outside the current folder, and the request does not name it"
        }
        return nil
    }

    /// Git reads a bare date in `--since`/`--until` at the current time of day: run at 18:12,
    /// `git log --since=2026-09-28 --until=2026-09-29` listed the commits of the 29th, not the 28th. A bare date
    /// here means the day, so it starts at midnight.
    static func gitDaysFromMidnight(_ command: [String]) -> [String] {
        let flags = "since|after|until|before"
        if let line = ToolRunner.shellLine(command) {
            return [line.replacingOccurrences(of: #"(--(?:\#(flags))[= ])(\d{4}-\d{2}-\d{2})(?=\s|$)"#, with: "$1\"$2 00:00\"", options: .regularExpression)]
        }
        var fixed = command
        for index in fixed.indices {
            let item = fixed[index]
            if item.range(of: #"^--(\#(flags))=\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
                fixed[index] = item + " 00:00"
            } else if index > 0, fixed[index - 1].range(of: #"^--(\#(flags))$"#, options: .regularExpression) != nil,
                      item.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
                fixed[index] = item + " 00:00"
            }
        }
        return fixed
    }

    /// The classifier's reading of a command, in the folder it runs in (a file's folder when a file is named).
    private func assessment(of call: ToolCall) -> Result<CommandAssessment, Rejection> {
        let named = (try? ToolRunner.resolve(call.path, workingDirectory: workingDirectory))?.path ?? CanonicalPath.resolved(call.path, relativeTo: workingDirectory)
        let directory = ToolRunner.folder(of: named)
        if let line = ToolRunner.shellLine(call.command) {
            return .success(CommandClassifier.assess(shellLine: line, workingDirectory: directory))
        }
        guard let program = call.command.first, let executable = ProcessEnvironment.resolve(program, relativeTo: directory) else {
            return .failure(Rejection(call, "\(call.command.first ?? "the program") is not installed on this Mac"))
        }
        return .success(CommandClassifier.assess(executable: executable, arguments: Array(call.command.dropFirst()), workingDirectory: directory))
    }

    private var effectiveRoots: [String] {
        (roots.isEmpty ? [workingDirectory] : roots).map { CanonicalPath.resolved($0) }
    }

    private func isInsideRoots(_ path: String) -> Bool {
        effectiveRoots.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Match an entire path on both sides. A shared file or folder name cannot authorize a different
    /// parent, and "../archive" must not be inferred from "../../archive".
    private func namesMutationPath(_ path: String, proposed: String) -> Bool {
        guard let originalMessage else { return false }
        var spellings = [path, (path as NSString).abbreviatingWithTildeInPath]
        if proposed.hasPrefix("../") || proposed.hasPrefix("/") || proposed.hasPrefix("~/") {
            spellings.append(proposed)
        }
        return spellings.contains { spelling in
            let escaped = NSRegularExpression.escapedPattern(for: spelling)
            let pattern = #"(?:^|[\s"'\x60(\[])"# + escaped + #"(?=/?(?:$|[\s"'\x60)\]]|[.,;:!?](?:\s|$)))"#
            return originalMessage.range(of: pattern, options: .regularExpression) != nil
        }
    }

    /// Whether `path` occurs in `text` as a whole path: "/a/b" is not named by "/a/b/c" (the thinker's task text
    /// carries the working folder's full path, and every parent folder is a prefix of it).
    private static func containsWholePath(_ text: String, _ path: String) -> Bool {
        var start = text.startIndex
        while let range = text.range(of: path, range: start ..< text.endIndex) {
            let after = text[range.upperBound...]
            // The path goes on if a path character follows; a dot goes on only if more non-space text follows it
            // ("/a/b.txt"), not at the end of a sentence ("in /a/b.").
            let continues = after.first.map { next in
                next == "/" || next.isLetter || next.isNumber || next == "-" || next == "_"
                    || (next == "." && (after.dropFirst().first.map { !$0.isWhitespace } ?? false))
            } ?? false
            if !continues { return true }
            start = range.upperBound
        }
        return false
    }

    /// Path components that say nothing about what the user meant: system folders and the home folder's own path.
    private static let genericComponents: Set<String> = ["users", "var", "private", "folders", "volumes", "system", "tmp", "opt", "usr"]

    /// Whether the request names this path: the path itself, or a distinctive component of it (a known folder like
    /// Downloads, a file name) appears as a word in the request.
    func isNamed(_ path: String) -> Bool {
        let text = request.lowercased()
        guard !text.isEmpty else { return false }
        if Self.containsWholePath(text, path.lowercased()) { return true }
        // Components of the home folder and of the workspace roots appear in every mention of the workspace itself
        // (the thinker's task text carries its full path), so they cannot name anything outside it.
        let home = Set(([FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)] + effectiveRoots)
            .flatMap { ($0 as NSString).pathComponents.map { $0.lowercased() } })
        let words = Set(text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "." && $0 != "-" && $0 != "_" }).map(String.init))
        return (path as NSString).pathComponents.map { $0.lowercased() }.contains { component in
            component.count >= 3 && !home.contains(component) && !Self.genericComponents.contains(component) && words.contains(component)
        }
    }

    /// Why a new file or folder cannot be made at `path`: empty, the current folder itself, or already there.
    private func newItemProblem(_ path: String, isFolder: Bool, label: String = "path", intoFolderAllowed: Bool = false) -> String? {
        let trimmed = path.trimmed
        if trimmed.isEmpty || (!intoFolderAllowed && (trimmed == "." || trimmed == "./" || trimmed == "~" || trimmed.hasSuffix("/") && !isFolder)) {
            return "the \(label) \(trimmed.isEmpty ? "is empty" : "\(trimmed.debugDescription) is not a new \(isFolder ? "folder" : "file") name")"
        }
        let resolved = CanonicalPath.resolved(trimmed, relativeTo: workingDirectory)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory)
        if intoFolderAllowed, exists, isDirectory.boolValue { return nil }
        if resolved == CanonicalPath.resolved(workingDirectory) { return "the \(label) is the current folder" }
        if exists { return "\(trimmed) already exists" }
        return nil
    }

    /// A refused call and the reason, phrased for the model and the progress log.
    struct Rejection: Error, Hashable {
        var call: ToolCall
        var reason: String

        init(_ call: ToolCall, _ reason: String) {
            self.call = call
            self.reason = reason
        }

        var message: String { "Rejected \(call.signature): \(reason)." }
    }
}
