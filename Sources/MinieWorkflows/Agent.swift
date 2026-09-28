import Foundation
import MinieCore
import MinieTools

/// Reason–Act agent (spec §7.3, §12). Each round the model writes a short, user-visible thought and either
/// answers or proposes up to three independent tool calls. The calls run in parallel through the dispatcher
/// (permission, budget, concurrency and cancellation gates); their bounded observations feed the next round.
/// The final answer is a separate streamed generation grounded in all observations.
///
/// Tools are read-only (files, Git, system facts), so untrusted file content can at most cause another
/// permission-checked read. Before the first round, deterministic grounding (current-folder listing, search for
/// names the request spells out, the definition site) gives the small model real names to work with.
enum Agent {
    enum Action: String, CaseIterable, Sendable {
        case listDirectory = "list_directory"
        case readFile = "read_file"
        case searchNames = "search_file_names"
        case searchContents = "search_file_contents"
        case fileInfo = "file_info"
        case gitStatus = "git_status"
        case gitDiff = "git_diff"
        case gitLog = "git_log"
        case currentTime = "current_time"
        case resolveDates = "resolve_dates"
        case computerInfo = "computer_info"
        case localeInfo = "locale_info"

        /// Whether `path` is meaningful (and must be resolved and permission-checked).
        var takesPath: Bool {
            switch self {
            case .currentTime, .resolveDates, .computerInfo, .localeInfo: false
            default: true
            }
        }
    }

    struct Step: Hashable, Sendable {
        var action: Action
        var path: String
        var query: String

        var signature: String {
            let target = action.takesPath ? path : ""
            let arguments = [target, query.isEmpty ? "" : query.debugDescription].filter { !$0.isEmpty }.joined(separator: ", ")
            return "\(action.rawValue)(\(arguments))"
        }
    }

    struct Observation {
        var step: Step
        var text: String
        /// The model's thought for the round that produced this observation, if any.
        var thought: String?
    }

    struct Decision {
        var thought: String
        var calls: [Step]
    }

    static let maxRounds = 5
    static let maxParallelCalls = 3

    static let decisionSchema = StructuredSchema.object(name: "AgentStep", description: "Reasoning and the next action.", properties: [
        .init("thought", .string(), description: "One short sentence: what is known so far and what to do next."),
        .init("action", .string(choices: ["call_tools", "answer"]), description: "call_tools to gather more information, answer when enough is known."),
        .init("calls", .array(of: .object(name: "ToolCall", properties: [
            .init("tool", .string(choices: Action.allCases.map(\.rawValue)), description: "Tool to run."),
            .init("path", .string(), description: "File or folder path (. is the current folder, ~ the home folder). Empty for tools without a path."),
            .init("query", .string(), description: "Search text, date phrase, or 'staged' for git_diff. Empty if not needed."),
        ]), description: "Independent tool calls to run now, in parallel. Empty when answering.", maxItems: maxParallelCalls)),
    ])

    /// Standard user folders a request may name ("my Downloads folder").
    static let knownFolders = ["Downloads", "Desktop", "Documents", "Pictures", "Music", "Movies", "Public", "Library"]

    static func knownFolder(in request: String) -> String? {
        let words = Set(request.split(whereSeparator: { !$0.isLetter }).map { $0.lowercased() })
        return knownFolders.first { words.contains($0.lowercased()) }.map { "~/\($0)" }
    }

    static let stepSchema = StructuredSchema.object(name: "FileStep", description: "The single next step.", properties: [
        .init("action", .string(choices: Action.allCases.map(\.rawValue)), description: "Which tool to use next, or answer when enough is known."),
        .init("path", .string(), description: "File or folder path. Use ~ for the home folder and . for the current folder. Empty for answer."),
        .init("query", .string(), description: "Text to search for, only for search actions. Empty otherwise."),
    ])

    // MARK: Routing

    static let fileTerms: Set<String> = [
        "file", "files", "folder", "folders", "directory", "directories", "dir", "path", "paths", "readme",
        "downloads", "desktop", "documents", "project", "repo", "repository", "codebase", "source", "sources",
        "subfolder", "subfolders", "contents", "filename", "filenames", "extension",
        // Code-structure questions about the current project.
        "class", "classes", "struct", "structs", "function", "functions", "method", "methods", "defined", "defines",
        "implemented", "implementation", "declared", "declares", "module", "modules",
        // Repository questions.
        "git", "commit", "commits", "branch", "branches", "diff", "staged", "unstaged", "uncommitted",
    ]

    /// Deterministic routing first (spec §12): only file- or repository-related requests pay for the agent loop.
    static func isFileRequest(_ request: String, history: [ChatTurn]) -> Bool {
        let recent = ([request] + history.suffix(2).filter { $0.role == .user }.map(\.text)).joined(separator: " ")
        if recent.contains("~/") || recent.range(of: #"(^|\s)\.{0,2}/[\w.-]+"#, options: .regularExpression) != nil { return true }
        if recent.range(of: #"\b[\w-]+\.(swift|md|txt|json|ya?ml|toml|py|js|ts|tsx|jsx|pdf|csv|log|plist|sh|zsh|c|h|m|mm|cpp|hpp|rs|go|java|kt|rb|php|html|css|xml|sql|ini|conf|env)\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        let words = recent.lowercased().split(whereSeparator: { !$0.isLetter })
        return words.contains { fileTerms.contains(String($0)) }
    }

    // MARK: Loop

    /// Runs the agent. With `requireMatches`, returns nil (so the caller answers without files) when the request
    /// was routed only because it names identifiers and none of them occur in the current folder.
    static func run(_ context: TaskContext, history: [ChatTurn], environment: [String], environmentSources: [SourceReference], requireMatches: Bool = false) async throws -> TaskResult? {
        let contextTokens = await context.model?.contextSize() ?? 4096
        // Observations share roughly 40 % of the context window across all steps.
        let observationBudget = TokenEstimate.bytes(forTokens: contextTokens * 2 / 5)
        let workingDirectory = context.request.workingDirectory ?? FileManager.default.currentDirectoryPath

        var observations: [Observation] = []
        var sources = environmentSources
        var warnings: [TaskWarning] = []
        var blocked = false
        var seen = Set<String>()

        // Deterministic first observation: the small model invents paths far less when it sees real names.
        let orientation = Step(action: .listDirectory, path: knownFolder(in: context.request.text) ?? ".", query: "")
        do {
            let (text, stepSources) = try await perform(orientation, context: context, limit: min(1_500, observationBudget / 4), workingDirectory: workingDirectory)
            observations.append(Observation(step: orientation, text: text))
            sources += stepSources
        } catch let failure as TaskFailure {
            if failure.code == .permissionRequired || failure.code == .permissionDenied { blocked = true }
            observations.append(Observation(step: orientation, text: "Not available: \(failure.message)"))
            warnings.append(TaskWarning(failure.code.rawValue, failure.message))
        }
        seen.insert(orientation.signature)

        // Deterministic pre-search for names the request already spells out ("Dispatcher", "Package.swift").
        var definition: Definition?
        var fileNameMatched = false
        // Follow-ups ("what is its aging threshold?") name nothing; reuse the previous user message's terms.
        var terms = SearchTerms.extract(context.request.text)
        if terms.isEmpty, let previous = history.last(where: { $0.role == .user }) {
            terms = SearchTerms.extract(previous.text)
        }
        for term in terms.prefix(3) {
            // A term naming an entry of the current folder ("Documentation") is covered by listing, not searching.
            var isFolder: ObjCBool = false
            if !term.isFileName, FileManager.default.fileExists(atPath: (workingDirectory as NSString).appendingPathComponent(term.text), isDirectory: &isFolder) {
                let listing = Step(action: .listDirectory, path: "./" + term.text, query: "")
                if isFolder.boolValue, seen.insert(listing.signature).inserted,
                   let (text, stepSources) = try? await perform(listing, context: context, limit: 1_500, workingDirectory: workingDirectory)
                {
                    await context.progress(progressMessage(listing))
                    observations.append(Observation(step: listing, text: text))
                    sources += stepSources
                }
                continue
            }
            let step = Step(action: term.isFileName ? .searchNames : .searchContents, path: ".", query: term.text)
            guard seen.insert(step.signature).inserted else { continue }
            let used = observations.reduce(0) { $0 + $1.text.utf8.count }
            await context.progress(progressMessage(step))
            if let (text, stepSources, matched, found) = try? await preSearch(step, context: context, limit: min(2_500, (observationBudget - used) / 2), workingDirectory: workingDirectory) {
                fileNameMatched = fileNameMatched || (matched && term.isFileName)
                definition = definition ?? found
                observations.append(Observation(step: step, text: text))
                sources += stepSources
            }
        }
        // Routed only by an identifier: continue only if this folder defines it (or has the named file).
        // Mere mentions ("What is SwiftUI?" with SwiftUI in the docs) are answered without file tools.
        if requireMatches, definition == nil, !fileNameMatched { return nil }

        // Read the definition site: questions like "what tables does SQLiteStore create" need its body.
        if let definition {
            let step = Step(action: .readFile, path: definition.path, query: "")
            let used = observations.reduce(0) { $0 + $1.text.utf8.count }
            let remaining = observationBudget - used
            if remaining > 800 {
                await context.progress("Reading \((definition.path as NSString).lastPathComponent) from line \(definition.line)")
                if let outcome = try? await context.invoke(ReadFileTool(), .init(path: definition.path, startLine: max(1, definition.line - 3), maxBytes: remaining * 2 / 3)) {
                    let file = outcome.value
                    var text = "\(file.path)"
                    if let lines = file.lines { text += " (lines \(lines.lowerBound)-\(lines.upperBound) of \(file.totalLines))" }
                    text += ":\n" + file.text
                    observations.append(Observation(step: step, text: clip(text, remaining * 2 / 3)))
                    sources += outcome.sources
                    seen.insert(Step(action: .readFile, path: definition.path, query: "").signature)
                }
            }
        }

        // Reason–act rounds. Leave one generation for the final answer.
        let rounds = min(maxRounds, max(0, context.policy.budget.maxGenerations - 1))
        for _ in 0 ..< rounds {
            compact(&observations, budget: observationBudget)
            let used = observations.reduce(0) { $0 + $1.text.utf8.count }
            let remaining = observationBudget - used
            guard remaining > 400 else { break }

            let raw: JSONValue
            do {
                raw = try await context.generateStructured(
                    Prompts.agentStep(context.request.text, history: history, workingDirectory: workingDirectory, scratchpad: scratchpad(observations)),
                    schema: decisionSchema
                )
            } catch let failure as TaskFailure where failure.code == .invalidStructuredOutput || failure.code == .budgetExceeded {
                warnings.append(TaskWarning("agentStopped", "Stopped gathering information early: \(failure.message)"))
                break
            }
            guard let decision = parseDecision(raw) else { break }
            let calls = decision.calls.filter { seen.insert($0.signature).inserted }.prefix(maxParallelCalls)
            guard !calls.isEmpty else { break }

            if !decision.thought.isEmpty { await context.progress(decision.thought) }
            await context.progress(calls.count == 1 ? progressMessage(calls[calls.startIndex]) : "Running \(calls.count) tools in parallel: " + calls.map(\.signature).joined(separator: ", "))

            // Independent calls run concurrently; the dispatcher serializes approvals and enforces slot limits.
            let share = max(400, remaining / calls.count)
            let outcomes = await withTaskGroup(of: (Int, Result<(String, [SourceReference]), TaskFailure>).self) { group in
                for (index, call) in calls.enumerated() {
                    group.addTask {
                        do {
                            return (index, .success(try await perform(call, context: context, limit: share, workingDirectory: workingDirectory)))
                        } catch let failure as TaskFailure {
                            return (index, .failure(failure))
                        } catch {
                            return (index, .failure(TaskFailure(.toolExecutionFailed, "\(call.signature) was cancelled or failed.")))
                        }
                    }
                }
                var collected: [(Int, Result<(String, [SourceReference]), TaskFailure>)] = []
                for await outcome in group { collected.append(outcome) }
                return collected.sorted { $0.0 < $1.0 }.map(\.1)
            }
            try Task.checkCancellation()
            for (index, (call, outcome)) in zip(calls, outcomes).enumerated() {
                let thought = index == 0 ? decision.thought : nil
                switch outcome {
                case .success(let (text, stepSources)):
                    observations.append(Observation(step: call, text: text, thought: thought))
                    sources += stepSources
                case .failure(let failure):
                    if failure.code == .permissionRequired || failure.code == .permissionDenied { blocked = true }
                    observations.append(Observation(step: call, text: "Not available: \(failure.message)", thought: thought))
                    warnings.append(TaskWarning(failure.code.rawValue, failure.message))
                }
            }
        }

        let request = Prompts.agentAnswer(
            context.request.text,
            history: history,
            workingDirectory: workingDirectory,
            observations: observations.map { ($0.step.signature, $0.text) },
            environment: environment
        )
        let answer = try await context.generateText(request, streamToUser: true)
        // An answer given without access the request needed is useful but partial (spec §18.1).
        return TaskResult(status: blocked ? .partial : .completed, value: .text(answer), warnings: warnings, sources: dedupe(sources))
    }

    /// Pre-search collects many matches, ranks definitions first, then clips, so the relevant place survives.
    struct Definition {
        var path: String
        var line: Int
    }

    static func preSearch(_ step: Step, context: TaskContext, limit: Int, workingDirectory: String) async throws -> (String, [SourceReference], Bool, Definition?) {
        let root = FileSystemPaths.canonical(step.path, relativeTo: workingDirectory)
        let mode: SearchFilesTool.Mode = step.action == .searchNames ? .names : .contents
        let outcome = try await context.invoke(SearchFilesTool(), .init(root: root, query: step.query, mode: mode, limit: 300))
        let output = outcome.value
        guard !output.matches.isEmpty else {
            return ("No matches for \(step.query.debugDescription) under \(output.root) (\(output.scannedFiles) files scanned).", [], false, nil)
        }
        var text = "\(output.matches.count) match(es) under \(output.root), most relevant first:\n" + render(output.matches, query: step.query, linesPerFile: 2)
        if let reason = output.incompleteReason { text += "\n[incomplete: \(reason)]" }
        // Prefer a definition in source code over prose that happens to read like one ("`actor Dispatcher` owns …").
        let definitions = output.matches.filter { isDefinition($0, query: step.query) }
        func isCode(_ match: SearchFilesTool.Match) -> Bool { codeExtensions.contains((match.path as NSString).pathExtension.lowercased()) }
        func isTest(_ match: SearchFilesTool.Match) -> Bool { match.path.range(of: "test", options: .caseInsensitive) != nil }
        func isNamedAfter(_ match: SearchFilesTool.Match) -> Bool {
            ((match.path as NSString).lastPathComponent as NSString).deletingPathExtension == step.query
        }
        let preferred = definitions.first { isCode($0) && isNamedAfter($0) }
            ?? definitions.first { isCode($0) && !isTest($0) }
            ?? definitions.first(where: isCode)
            ?? definitions.first
        let definition = preferred.flatMap { match in
            match.line.map { Definition(path: (output.root as NSString).appendingPathComponent(match.path), line: $0) }
        }
        return (clip(text, limit), outcome.sources, true, definition)
    }

    static func parseDecision(_ value: JSONValue) -> Decision? {
        let thought = value["thought"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard value["action"]?.stringValue != "answer" else { return Decision(thought: thought, calls: []) }
        let calls = (value["calls"]?.arrayValue ?? []).compactMap { call -> Step? in
            guard let raw = call["tool"]?.stringValue, let action = Action(rawValue: raw) else { return nil }
            let path = call["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let query = call["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Step(action: action, path: path.isEmpty ? "." : path, query: query)
        }
        return Decision(thought: thought, calls: calls)
    }

    /// Scratchpad for the next decision: each call with its observation, and the round's thought.
    static func scratchpad(_ observations: [Observation]) -> [(String, String)] {
        observations.map { observation in
            let label = observation.thought.map { "Thought: \($0)\nAction: \(observation.step.signature)" } ?? observation.step.signature
            return (label, observation.text)
        }
    }

    /// Keeps the scratchpad within budget by shortening the oldest observations first (spec §13 compaction).
    static func compact(_ observations: inout [Observation], budget: Int) {
        var total = observations.reduce(0) { $0 + $1.text.utf8.count }
        var index = 0
        while total > budget, index < observations.count - 1 {
            let before = observations[index].text.utf8.count
            observations[index].text = clip(observations[index].text, 300)
            total -= before - observations[index].text.utf8.count
            index += 1
        }
    }

    static func progressMessage(_ step: Step) -> String {
        switch step.action {
        case .listDirectory: "Listing \(step.path)"
        case .readFile: "Reading \(step.path)"
        case .searchNames: "Searching for files named \(step.query.debugDescription) in \(step.path)"
        case .searchContents: "Searching for \(step.query.debugDescription) in \(step.path)"
        case .fileInfo: "Inspecting \(step.path)"
        case .gitStatus: "Checking Git status"
        case .gitDiff: "Reading \(step.query.lowercased() == "staged" ? "staged" : "unstaged") changes"
        case .gitLog: "Reading Git history"
        case .currentTime: "Checking the time"
        case .resolveDates: "Resolving dates"
        case .computerInfo: "Checking this Mac"
        case .localeInfo: "Checking language and region"
        }
    }

    /// Runs one step through the dispatcher and renders a bounded, model-readable observation.
    static func perform(_ step: Step, context: TaskContext, limit: Int, workingDirectory: String) async throws -> (String, [SourceReference]) {
        guard step.action.takesPath else {
            return try await perform(step.action, path: workingDirectory, query: step.query, context: context, limit: limit)
        }
        let (path, note) = try resolve(step.path, workingDirectory: workingDirectory)
        let (text, sources) = try await perform(step.action, path: path, query: step.query, context: context, limit: limit)
        return (note.map { "(\($0))\n" + text } ?? text, sources)
    }

    /// Resolves a model-proposed path. A path that does not exist is repaired by trying its trailing components
    /// inside the current folder ("~/.minie/Package.swift" → "./Package.swift"); if nothing matches, the step fails
    /// as "does not exist" without a permission prompt for a path the user never mentioned.
    static func resolve(_ proposed: String, workingDirectory: String) throws -> (path: String, note: String?) {
        let manager = FileManager.default
        let path = FileSystemPaths.canonical(proposed, relativeTo: workingDirectory)
        if manager.fileExists(atPath: path) { return (path, nil) }
        let components = (((proposed as NSString).expandingTildeInPath) as NSString).pathComponents.filter { $0 != "/" && $0 != "." }
        // The model often names the current folder itself ("./minie" or "minie/Sources" while inside minie).
        let folderName = (workingDirectory as NSString).lastPathComponent
        if let index = components.lastIndex(of: folderName) {
            let rest = components[(index + 1)...].joined(separator: "/")
            let candidate = rest.isEmpty ? FileSystemPaths.canonical(workingDirectory) : FileSystemPaths.canonical(rest, relativeTo: workingDirectory)
            if manager.fileExists(atPath: candidate) {
                return (candidate, "\(proposed) is the current folder; using \(candidate)")
            }
        }
        for start in components.indices {
            let tail = components[start...].joined(separator: "/")
            let candidate = FileSystemPaths.canonical(tail, relativeTo: workingDirectory)
            if manager.fileExists(atPath: candidate) {
                return (candidate, "\(proposed) does not exist; using \(candidate) instead")
            }
        }
        throw TaskFailure(.invalidInput, "\(proposed) does not exist.")
    }

    static func perform(_ action: Action, path: String, query: String, context: TaskContext, limit: Int) async throws -> (String, [SourceReference]) {
        let step = Step(action: action, path: path, query: query)
        switch step.action {
        case .listDirectory:
            let outcome = try await context.invoke(ListDirectoryTool(), .init(path: path, limit: 200))
            var text = "\(outcome.value.path) contains \(outcome.value.totalEntries) item(s):\n"
            text += outcome.value.entries.map { $0.kind == "directory" ? $0.name + "/" : $0.name }.joined(separator: "\n")
            return (clip(text, limit), outcome.sources)
        case .readFile:
            let outcome = try await context.invoke(ReadFileTool(), .init(path: path, maxBytes: limit))
            let file = outcome.value
            var text = "\(file.path)"
            if let lines = file.lines { text += " (lines \(lines.lowerBound)-\(lines.upperBound) of \(file.totalLines))" }
            text += ":\n" + file.text
            if file.truncated { text += "\n[truncated]" }
            return (clip(text, limit), outcome.sources)
        case .searchNames, .searchContents:
            guard !step.query.isEmpty else { throw TaskFailure(.invalidInput, "A search needs search text.") }
            let mode: SearchFilesTool.Mode = step.action == .searchNames ? .names : .contents
            let outcome = try await context.invoke(SearchFilesTool(), .init(root: path, query: step.query, mode: mode, limit: 40))
            let output = outcome.value
            var text = output.matches.isEmpty
                ? "No matches for \(step.query.debugDescription) under \(output.root) (\(output.scannedFiles) files scanned)."
                : "\(output.matches.count) match(es) under \(output.root):\n" + render(output.matches, query: step.query)
            if let reason = output.incompleteReason { text += "\n[incomplete: \(reason)]" }
            return (clip(text, limit), outcome.sources)
        case .fileInfo:
            let outcome = try await context.invoke(FileInfoTool(), .init(path: path))
            return (outcome.value.summary, outcome.sources)
        case .gitStatus:
            let outcome = try await context.invoke(GitTool(), .init(.status, directory: path))
            guard let status = outcome.value.status else { throw TaskFailure(.toolExecutionFailed, "Could not parse git status.") }
            return (clip(GitStatusHandler.render(status, repository: outcome.value.repository), limit), outcome.sources)
        case .gitDiff:
            let staged = query.lowercased().contains("staged") && !query.lowercased().contains("unstaged")
            let outcome = try await context.invoke(GitTool(), .init(staged ? .diffStaged : .diffUnstaged, directory: path))
            let text = outcome.value.text.isEmpty ? "No \(staged ? "staged" : "unstaged") changes." : outcome.value.text
            return (clip("\(staged ? "Staged" : "Unstaged") changes in \(outcome.value.repository):\n" + text, limit), outcome.sources)
        case .gitLog:
            let outcome = try await context.invoke(GitTool(), .init(.log, directory: path, limit: 15))
            return (clip("Recent commits (hash, author, date, subject):\n" + outcome.value.text, limit), outcome.sources)
        case .currentTime:
            let outcome = try await context.invoke(ClockTool(), .init())
            return (outcome.value.summary, outcome.sources)
        case .resolveDates:
            let outcome = try await context.invoke(DateResolverTool(), .init(text: query.isEmpty ? context.request.text : query))
            return (outcome.value.dates.isEmpty ? "No dates found in \(query.debugDescription)." : outcome.value.summary, outcome.sources)
        case .computerInfo:
            let outcome = try await context.invoke(ComputerInfoTool(), .init())
            return (outcome.value.summary, outcome.sources)
        case .localeInfo:
            let outcome = try await context.invoke(LocaleInfoTool(), .init())
            return (outcome.value.summary, outcome.sources)
        }
    }

    static let definitionPattern = #"\b(actor|class|struct|enum|protocol|extension|func|typealias|def|interface|type|fn)\s+"#

    /// Groups matches by file and puts files whose lines define the query (e.g. "actor Dispatcher") first,
    /// then source code, then other files, so a short list surfaces the most relevant places.
    static let codeExtensions: Set<String> = ["swift", "m", "mm", "c", "h", "cpp", "hpp", "rs", "go", "py", "js", "ts", "tsx", "kt", "java", "rb"]

    /// A code-looking declaration of `query`, not inside a comment or inline code in prose.
    static func isDefinition(_ match: SearchFilesTool.Match, query: String) -> Bool {
        guard let text = match.text,
              let regex = try? NSRegularExpression(pattern: definitionPattern + NSRegularExpression.escapedPattern(for: query) + #"\b"#),
              let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(found.range, in: text)
        else { return false }
        let before = text[..<range.lowerBound]
        let commentStarts = ["//", "/*", "*", "#", "--", ";"]
        if commentStarts.contains(where: { text.hasPrefix($0) }) || before.contains("//") { return false }
        // An odd number of backticks before the match means it is inside inline code in prose.
        return before.filter { $0 == "`" }.count % 2 == 0
    }

    static func render(_ matches: [SearchFilesTool.Match], query: String, linesPerFile: Int = 5) -> String {
        func isDefinition(_ match: SearchFilesTool.Match) -> Bool { Self.isDefinition(match, query: query) }
        var order: [String] = []
        var byFile: [String: [SearchFilesTool.Match]] = [:]
        for match in matches {
            if byFile[match.path] == nil { order.append(match.path) }
            byFile[match.path, default: []].append(match)
        }
        func rank(_ path: String) -> Int {
            if byFile[path]!.contains(where: isDefinition) { return 0 }
            return codeExtensions.contains((path as NSString).pathExtension.lowercased()) ? 1 : 2
        }
        let files = order.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        return files.map { path in
            let lines = byFile[path]!.sorted { isDefinition($0) && !isDefinition($1) }.prefix(linesPerFile)
            let details = lines.compactMap { match in match.line.map { "  \($0): \(match.text ?? "")" } }
            let marker = rank(path) == 0 ? " [defines \(query)]" : ""
            return ([path + marker] + details).joined(separator: "\n")
        }.joined(separator: "\n")
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        return String(decoding: Array(text.utf8.prefix(max(0, limit - 20))), as: UTF8.self) + "\n[truncated]"
    }

    static func dedupe(_ sources: [SourceReference]) -> [SourceReference] {
        var seen = Set<String>()
        return sources.filter { seen.insert("\($0.kind)|\($0.identity)|\($0.locator ?? "")").inserted }
    }
}

/// Extracts terms a request names explicitly: quoted text, identifiers (CamelCase, snake_case, dotted names),
/// file names, and capitalized words that are not at the start of a sentence.
enum SearchTerms {
    struct Term: Hashable {
        var text: String
        var isFileName: Bool
    }

    static let commonCapitalized: Set<String> = Set([
        "I", "Mac", "Minie", "Swift", "Apple", "What", "Which", "Where", "Who", "How", "Why", "When", "Find", "Show",
        "List", "Please", "The", "A", "An", "Is", "Are", "Does", "Do", "Can", "Could", "Tell", "Give", "Read",
    ]).union(Agent.knownFolders)

    static func extract(_ request: String) -> [Term] {
        var terms: [Term] = []
        func add(_ text: String) {
            let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: " .,;:!?()[]{}"))
            guard trimmed.count >= 3, !terms.contains(where: { $0.text == trimmed }) else { return }
            let isFileName = trimmed.range(of: #"^[\w-]+\.[A-Za-z0-9]{1,5}$"#, options: .regularExpression) != nil
            terms.append(Term(text: trimmed, isFileName: isFileName))
        }
        // Quoted text first: it is the most explicit.
        for pattern in [#""([^"]+)""#, #"`([^`]+)`"#, #"'([^']{3,})'"#] {
            let regex = try? NSRegularExpression(pattern: pattern)
            for match in regex?.matches(in: request, range: NSRange(request.startIndex..., in: request)) ?? [] {
                if let range = Range(match.range(at: 1), in: request) { add(String(request[range])) }
            }
        }
        let words = request.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var phrase: [String] = []
        func flushPhrase() {
            // Consecutive capitalized words form one term ("Private Cloud Compute").
            if phrase.count > 1 { add(phrase.joined(separator: " ")) } else if let single = phrase.first, single.count >= 3 { add(single) }
            phrase = []
        }
        for (index, raw) in words.enumerated() {
            let word = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?()[]{}\"'`"))
            let endsClause = raw.last.map { ",;:.!?)".contains($0) } ?? false
            let isFileName = word.range(of: #"^[\w-]+\.[A-Za-z0-9]{1,5}$"#, options: .regularExpression) != nil
            let isIdentifier = word.range(of: #"^[A-Za-z_][A-Za-z0-9_]*([a-z][A-Z]|_)[A-Za-z0-9_]*$"#, options: .regularExpression) != nil
            // Codes such as ADR-0001, RFC 9110-style tags, v2-beta.
            let isCode = word.range(of: #"^[A-Za-z]+-?[0-9]+[A-Za-z0-9-]*$"#, options: .regularExpression) != nil
            let sentenceStart = index == 0 || words[index - 1].hasSuffix(".") || words[index - 1].hasSuffix("?")
            let isCapitalized = word.first?.isUppercase == true && !sentenceStart && !commonCapitalized.contains(word)
            if isFileName || isIdentifier || isCode {
                flushPhrase()
                if word.count >= 3 { add(word) }
            } else if isCapitalized {
                phrase.append(word)
                if endsClause { flushPhrase() }
            } else {
                flushPhrase()
            }
        }
        flushPhrase()
        return terms
    }
}
