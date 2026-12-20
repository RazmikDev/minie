import Foundation
import MinieCore
import MinieTools

/// Runs one model-proposed tool call through the dispatcher (permission, budget, concurrency and cancellation
/// gates) and renders a bounded, model-readable observation. File changes require exact paths.
struct ToolRunner {
    /// What a call produced: text for the scratchpad, the sources it touched, and the source label facts from it
    /// default to (a path relative to the current folder, else the tool name).
    struct Observed {
        var text: String
        var sources: [SourceReference]
        var source: String? = nil
        /// The call ran but did not succeed (a command that exited non-zero): its output says why.
        var failed = false
        /// Why it failed, when the program said so or was killed: reported as a problem, never only as a finding.
        var problem: String? = nil

        /// Prepends a note about how the path was resolved.
        func noting(_ note: String?) -> Observed {
            Observed(text: note.map { "(\($0))\n" + text } ?? text, sources: sources, source: source, failed: failed, problem: problem)
        }
    }

    typealias Attempt = Result<Observed, TaskFailure>

    let context: TaskContext
    let workingDirectory: String

    init(_ context: TaskContext) {
        self.context = context
        workingDirectory = context.workingDirectory
    }

    /// Performs the call, turning any error into a failure the scratchpad can record.
    func attempt(_ call: ToolCall, limit: Int) async -> Attempt {
        do { return .success(labeled(try await perform(call, limit: limit), for: call)) }
        catch let failure as TaskFailure { return .failure(failure) }
        catch { return .failure(TaskFailure(.toolExecutionFailed, "\(call.signature) was cancelled or failed.")) }
    }

    /// Independent calls run concurrently; the dispatcher serializes approvals and enforces slot limits.
    func attemptInParallel(_ calls: [ToolCall], limit: Int) async -> [Attempt] {
        await withTaskGroup(of: (Int, Attempt).self) { group in
            for (index, call) in calls.enumerated() {
                group.addTask { (index, await attempt(call, limit: limit)) }
            }
            var collected: [(Int, Attempt)] = []
            for await outcome in group { collected.append(outcome) }
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func perform(_ call: ToolCall, limit: Int) async throws -> Observed {
        if call.tool.changesFiles { return try await change(call) }
        if call.tool.readsWeb { return try await readWeb(call, limit: limit) }
        guard call.tool.takesPath else { return try await read(call.tool, path: workingDirectory, query: call.query, limit: limit) }
        var (path, note) = try Self.resolve(call.path, workingDirectory: workingDirectory)
        if call.tool.takesFolder { path = Self.folder(of: path) }
        if call.tool == .runCommand {
            return try await runCommand(call.command, in: path, limit: limit).noting(note)
        }
        return try await read(call.tool, path: path, query: call.query, limit: limit).noting(note)
    }

    /// Source a fact defaults to: the file or folder the call touched (relative to the current folder, to save
    /// tokens), else the tool name. Line numbers come from the extractor, not the read range.
    func labeled(_ observed: Observed, for call: ToolCall) -> Observed {
        var observed = observed
        if let file = observed.sources.first(where: { $0.kind == .file || $0.kind == .git }) {
            observed.source = Self.relative(file.identity, to: workingDirectory)
        } else if let page = observed.sources.first(where: { $0.kind == .http }) {
            observed.source = page.identity
        } else {
            observed.source = call.tool.rawValue
        }
        return observed
    }

    /// Reads with an explicit start line and size, as grounding does for a definition site.
    func read(_ path: String, from line: Int, maxBytes: Int) async throws -> Observed {
        let outcome = try await context.invoke(ReadFileTool(), .init(path: path, startLine: line, maxBytes: maxBytes))
        return Observed(text: ObservationText.read(outcome.value).clipped(to: maxBytes), sources: outcome.sources)
    }

    // MARK: Read-only tools

    private func read(_ tool: ActorTool, path: String, query: String, limit: Int) async throws -> Observed {
        switch tool {
        case .listDirectory:
            let outcome = try await context.invoke(ListDirectoryTool(), .init(path: path, limit: 200))
            return Observed(text: ObservationText.listing(outcome.value).clipped(to: limit), sources: outcome.sources)
        case .readFile:
            return try await read(path, from: ObservationText.startLine(in: query) ?? 1, maxBytes: limit)
        case .searchNames, .searchContents:
            guard !query.isEmpty else { throw TaskFailure(.invalidInput, "A search needs search text.") }
            let mode: SearchFilesTool.Mode = tool == .searchNames ? .names : .contents
            let outcome = try await context.invoke(SearchFilesTool(), .init(root: path, query: query, mode: mode, limit: 40))
            return Observed(text: ObservationText.matches(outcome.value, query: query).clipped(to: limit), sources: outcome.sources)
        case .fileInfo:
            let outcome = try await context.invoke(FileInfoTool(), .init(path: path))
            return Observed(text: outcome.value.summary, sources: outcome.sources)
        case .currentTime:
            let outcome = try await context.invoke(ClockTool(), .init())
            return Observed(text: outcome.value.summary, sources: outcome.sources)
        case .resolveDates:
            let outcome = try await context.invoke(DateResolverTool(), .init(text: query.isEmpty ? context.request.text : query))
            return Observed(text: outcome.value.dates.isEmpty ? "No dates found in \(query.debugDescription)." : outcome.value.summary, sources: outcome.sources)
        case .computerInfo:
            let outcome = try await context.invoke(ComputerInfoTool(), .init())
            return Observed(text: outcome.value.summary, sources: outcome.sources)
        case .localeInfo:
            let outcome = try await context.invoke(LocaleInfoTool(), .init())
            return Observed(text: outcome.value.summary, sources: outcome.sources)
        case .listTools:
            // Minie's own declarations and this session's policy: nothing on the Mac is read, so no gate applies.
            return Observed(text: await ToolCatalog.current(policy: context.policy).text.clipped(to: limit), sources: [])
        case .runCommand, .fetchURL, .openPage, .createFile, .createFolder, .moveItem, .copyItem, .replaceText, .appendText:
            throw TaskFailure(.invalidInput, "\(tool.rawValue) is not a local read-only tool.")
        }
    }

    // MARK: Changes and commands

    /// File changes. Each goes through the mutation protocol of its tool: prepare, ask the user, recheck, apply,
    /// verify. Paths that do not exist yet are resolved against the current folder, never "repaired".
    func change(_ call: ToolCall, literal: FileChange? = nil) async throws -> Observed {
        func newPath(_ path: String) throws -> String { try NewPath.canonical(path, relativeTo: workingDirectory) }
        func existingPath() throws -> String {
            try Self.existingMutationPath(call.path, workingDirectory: workingDirectory, roots: context.policy.workspaceRoots)
        }
        switch call.tool {
        case .createFile:
            let outcome = try await context.invoke(CreateFileTool(), .init(path: try newPath(call.path), content: call.content))
            return Observed(text: "Created \(outcome.value.path) (\(outcome.value.bytes) bytes).", sources: outcome.sources)
        case .createFolder:
            let outcome = try await context.invoke(CreateFolderTool(), .init(path: try newPath(call.path)))
            return Observed(text: outcome.value.created ? "Created folder \(outcome.value.path)." : "\(outcome.value.path) already exists.", sources: outcome.sources)
        case .moveItem, .copyItem:
            let source = try existingPath()
            let mode: TransferItemTool.Mode = call.tool == .moveItem ? .move : .copy
            let outcome = try await context.invoke(TransferItemTool(), .init(mode, source: source, destination: try newPath(call.destination)))
            let verb = mode == .move ? "Moved" : "Copied"
            return Observed(text: "\(verb) \(outcome.value.source) → \(outcome.value.destination).", sources: outcome.sources)
        case .replaceText:
            let path = try existingPath()
            // Snapshot first; the replacement applies only if the file is unchanged when the user approves.
            let snapshot = try await context.invoke(ReadFileTool(), .init(path: path, maxBytes: .max))
            try literal?.checkReplacement(in: snapshot.value.text)
            let outcome = try await context.invoke(ReplaceTextTool(), .init(path: path, find: call.query, replacement: call.content, expectedDigest: snapshot.value.digest))
            if let literal {
                return Observed(text: "Replaced \(call.query.debugDescription) with \(call.content.debugDescription) in \(literal.call.path).", sources: outcome.sources)
            }
            return Observed(text: "Replaced \(outcome.value.replacements) occurrence(s) in \(outcome.value.path).", sources: outcome.sources)
        case .appendText:
            let path = try existingPath()
            let snapshot = try await context.invoke(ReadFileTool(), .init(path: path, maxBytes: .max))
            let outcome = try await context.invoke(AppendTextTool(), .init(path: path, text: call.content, expectedDigest: snapshot.value.digest))
            return Observed(text: "Added \(outcome.value.appendedBytes) bytes at the end of \(outcome.value.path).", sources: outcome.sources)
        default:
            throw TaskFailure(.invalidInput, "\(call.tool.rawValue) does not change files.")
        }
    }

    /// Runs a model-proposed command, output captured rather than streamed. An argument array goes to `ExecTool`
    /// as given; a single item that is a whole command line ("ls Sources | wc -l") goes to `ShellTool`, the line
    /// exactly as the model wrote it. Either way the classifier decides: read-only commands run sandboxed at once,
    /// others after approval, and none in offline/read-only mode unless sandboxed.
    private func runCommand(_ command: [String], in directory: String, limit: Int) async throws -> Observed {
        let run = Self.builtInDiffs(command)
        guard let program = run.first else { throw TaskFailure(.invalidInput, "run_command needs a command.") }
        if let line = Self.shellLine(run), let written = Self.shellLine(command) {
            let outcome = try await context.invoke(ShellTool(), .init(line: line, workingDirectory: directory))
            return Observed(text: ObservationText.command(line: written, in: directory, output: outcome.value).clipped(to: limit), sources: outcome.sources,
                            failed: !outcome.value.succeeded, problem: Self.problem(written, outcome.value))
        }
        let arguments = ExecTool.Arguments(program: program, arguments: Array(run.dropFirst()), workingDirectory: directory)
        let outcome = try await context.invoke(ExecTool(), arguments)
        return Observed(text: ObservationText.command(command, in: directory, output: outcome.value).clipped(to: limit), sources: outcome.sources,
                        failed: !outcome.value.succeeded, problem: Self.problem(ShellQuoting.render(command), outcome.value))
    }

    /// "`git log …` exited with status 128: fatal: ambiguous argument …" when a command failed and said why, or was
    /// killed. A non-zero exit with nothing on stderr (grep without a match, diff with differences) is an answer,
    /// not a problem.
    static func problem(_ command: String, _ output: ProcessOutput) -> String? {
        guard let status = output.exitStatus else {
            return "`\(command)` was terminated by signal \(output.terminatingSignal ?? 0)"
        }
        guard status != 0, let reason = output.stderr.split(whereSeparator: \.isNewline).map({ String($0).trimmed }).first(where: { !$0.isEmpty }) else { return nil }
        return "`\(command)` exited with status \(status): \(reason)"
    }

    /// Git with its own diff, never a program from the configuration. The command environment switches external
    /// diffs off by setting `diff.external` empty, which `git diff` then tries to run ("cannot run : No such file or
    /// directory", "external diff died"); `--no-ext-diff` switches them off per command, and `--no-textconv` does the
    /// same for conversion filters, as `GitTool` does. The observation shows the command as the model wrote it.
    static func builtInDiffs(_ command: [String]) -> [String] {
        let diffing = ["diff", "show", "log", "whatchanged"]
        if let line = shellLine(command) {
            let pattern = #"(^|[;&|(]\s*)(\S*\bgit(?:\s+-C\s+\S+)?\s+)("# + diffing.joined(separator: "|") + #")(?=\s|$)"#
            return [line.replacingOccurrences(of: pattern, with: "$1$2$3 --no-ext-diff --no-textconv", options: .regularExpression)]
        }
        guard let program = command.first, (program as NSString).lastPathComponent == "git",
              let subcommand = GitWords.subcommand(Array(command.dropFirst())), diffing.contains(subcommand),
              let index = command.dropFirst().firstIndex(of: subcommand) else { return command }
        var hardened = command
        hardened.insert(contentsOf: ["--no-ext-diff", "--no-textconv"], at: index + 1)
        return hardened
    }

    /// The command line when `command` is one item holding a whole line rather than a program name.
    static func shellLine(_ command: [String]) -> String? {
        guard command.count == 1, let line = command.first?.trimmed, line.contains(where: \.isWhitespace) else { return nil }
        return line
    }

    // MARK: Web

    /// Reads a page: over HTTP (`fetch_url`) or rendered in Safari (`open_page`). Each site is approved first.
    private func readWeb(_ call: ToolCall, limit: Int) async throws -> Observed {
        let outcome = call.tool == .openPage
            ? try await context.invoke(BrowserPageTool(), .init(url: call.query))
            : try await context.invoke(FetchURLTool(), .init(url: call.query))
        return Observed(text: ObservationText.page(outcome.value, limit: limit), sources: outcome.sources)
    }

    // MARK: Paths

    /// Validate again just before use. An earlier call may have moved the vetted item. Never substitute
    /// another file with the same name or let a transfer take a workspace root or one of its ancestors.
    static func existingMutationPath(_ proposed: String, workingDirectory: String, roots: [String]) throws(TaskFailure) -> String {
        // A transfer operates on the last component as written. Resolving a link here
        // would move the file it points to, leaving a dangling link behind.
        if let item = try? NewPath.canonical(proposed, relativeTo: workingDirectory),
           (try? FileManager.default.destinationOfSymbolicLink(atPath: item)) != nil {
            throw TaskFailure(.invalidInput, "\(proposed) is a symbolic link. Please specify the target explicitly.")
        }
        let path = CanonicalPath.resolved(proposed, relativeTo: workingDirectory)
        guard FileManager.default.fileExists(atPath: path) else {
            throw TaskFailure(.invalidInput, "\(proposed) does not exist")
        }
        guard !(roots + [workingDirectory]).contains(where: { PathScope.contains(path, CanonicalPath.resolved($0)) }) else {
            throw TaskFailure(.invalidInput, "\(proposed) is or contains a workspace root")
        }
        return path
    }

    /// Resolves a model-proposed path. A path that does not exist is repaired by trying its trailing components
    /// inside the current folder ("~/.minie/Package.swift" → "./Package.swift"); if nothing matches, the step fails
    /// as "does not exist" without a permission prompt for a path the user never mentioned.
    static func resolve(_ proposed: String, workingDirectory: String) throws -> (path: String, note: String?) {
        let manager = FileManager.default
        let path = CanonicalPath.resolved(proposed, relativeTo: workingDirectory)
        if manager.fileExists(atPath: path) { return (path, nil) }
        let components = (((proposed as NSString).expandingTildeInPath) as NSString).pathComponents.filter { $0 != "/" && $0 != "." }
        // The model often names the current folder itself ("./minie" or "minie/Sources" while inside minie).
        let folderName = (workingDirectory as NSString).lastPathComponent
        if let index = components.lastIndex(of: folderName) {
            let rest = components[(index + 1)...].joined(separator: "/")
            let candidate = rest.isEmpty ? CanonicalPath.resolved(workingDirectory) : CanonicalPath.resolved(rest, relativeTo: workingDirectory)
            if manager.fileExists(atPath: candidate) {
                return (candidate, "\(proposed) is the current folder; using \(candidate)")
            }
        }
        for start in components.indices {
            let tail = components[start...].joined(separator: "/")
            let candidate = CanonicalPath.resolved(tail, relativeTo: workingDirectory)
            if manager.fileExists(atPath: candidate) {
                return (candidate, "\(proposed) does not exist; using \(candidate) instead")
            }
        }
        throw TaskFailure(.invalidInput, "\(proposed) does not exist.")
    }

    /// The path itself when it is a folder, else the folder containing it.
    static func folder(of path: String) -> String {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else { return path }
        return (path as NSString).deletingLastPathComponent
    }

    static func relative(_ path: String, to base: String) -> String {
        let root = CanonicalPath.resolved(base)
        if path == root { return "." }
        return path.hasPrefix(root + "/") ? "./" + path.dropFirst(root.count + 1) : path
    }
}
