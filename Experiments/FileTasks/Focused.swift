import Foundation
import MinieCore
import MinieTools

// An intentionally small task handler for comparison only. Never registered by the CLI.
struct Focused: TaskHandler {
    enum Strategy { case one, split, bound, search }
    let strategy: Strategy
    var kind: TaskKind {
        switch strategy {
        case .one: "one"
        case .split: "split"
        case .bound: "bound"
        case .search: "search"
        }
    }
    let retrySafety = RetrySafety.requiresReconciliation

    enum Operation: String, CaseIterable, Decodable {
        case filename, contents, move, copy, replace, fetch, webSearch, other
    }

    struct Plan: Decodable {
        var operation: Operation?
        var query: String?
        var folder: String?
        var source: String?
        var destination: String?
        var replacement: String?
    }

    // Short single-turn requests only. Keep quoted phrases together. The model may abstain.
    static func spans(_ text: String) throws -> [String] {
        let pattern = try NSRegularExpression(pattern: #""([^"]+)"|\x60([^\x60]+)\x60|([^\s,;"]+)"#)
        var choices = ["unspecified"]
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            for index in 1 ... 3 {
                guard let range = Range(match.range(at: index), in: text) else { continue }
                var span = String(text[range])
                if index == 3, let end = span.last, ".!?".contains(end) { span.removeLast() }
                if !span.isEmpty, !choices.contains(span) { choices.append(span) }
            }
        }
        return choices
    }

    static let examples = """
    Pick the single operation requested. Examples:
    Find *.png under photos → filename
    Which names include budget? → filename
    Where is the phrase "early bird" mentioned? → contents
    Which files contain ticket ABC-7? → contents
    Put X in photos and leave the original in place → copy
    Rename X to Y → move
    In X change red to blue → replace
    Read https://example.org → fetch
    Look up weather forecasts online → webSearch
    Explain how to rename X → other
    """

    // Shared executor. Compare one broad schema, operation then arguments, and the latter
    // with short examples and argument choices grounded in the user's message.
    func plan(_ context: TaskContext, folders: [String]) async throws -> Plan {
        if strategy == .search { return try await searchPlan(context, folders: folders) }
        typealias Field = StructuredSchema.Property
        let operation = Field("operation", .string(choices: Operation.allCases.map(\.rawValue)),
                              description: "filename for name or glob, contents for text inside files, move includes rename, copy keeps original, replace edits text, fetch reads a URL, webSearch finds sites, other for unsupported or multiple tasks.")
        let text: StructuredSchema = strategy == .bound ? .string(choices: try Self.spans(context.request.text)) : .string()
        let query = Field("query", text, description: "Literal search pattern or text to replace, without quotes.")
        let folder = Field("folder", .string(choices: folders), description: "Scope of file search. Use . unless a folder is specified.")
        let source = Field("source", text, description: "Existing file path exactly as written, without quotes.")
        let destination = Field("destination", text, description: "New filename, path or destination folder exactly as written, without quotes.")
        let replacement = Field("replacement", text, description: "New text to substitute, without quotes.")

        func generate(_ fields: [Field], task: String) async throws -> Plan {
            let instructions = strategy != .bound ? "Extract one request. Copy values literally. Use empty strings for unused text fields. Do not invent paths."
                : task == "operation" ? Self.examples : "Select the exact \(task) from the request. Use unspecified if missing."
            let request = ModelRequest(templateID: "experiment." + task, instructions: instructions,
                                       prompt: "Request: \(context.request.text)\nExtract \(task).",
                                       maximumResponseTokens: 160, temperature: 0)
            let value = try await context.generateStructured(request, schema: .object(name: "Request", properties: fields))
            return try value.decode(Plan.self)
        }

        if strategy == .one { return try await generate([operation, query, folder, source, destination, replacement], task: "plan") }
        let choice = try await generate([operation], task: "operation")
        guard let selected = choice.operation else { return choice }
        let fields: [Field]
        switch selected {
        case .filename, .contents: fields = [query, folder]
        case .move, .copy: fields = [source, destination]
        case .replace: fields = [source, query, replacement]
        default: return choice
        }
        var plan = try await generate(fields, task: selected.rawValue + " arguments")
        plan.operation = selected
        return plan
    }

    func run(_ context: TaskContext) async throws -> TaskResult {
        let root = context.workingDirectory
        let listing = try await context.invoke(ListDirectoryTool(), .init(path: root))
        let folders = ["."] + listing.value.entries.filter { $0.kind == .directory && context.request.text.contains($0.name) }.map(\.name)
        let request = try await plan(context, folders: folders)
        let op = request.operation ?? .other
        await context.progress(op.rawValue, kind: .decision)
        func literal(_ value: String?) throws -> String {
            guard let value, !value.isEmpty, context.request.text.contains(value) else {
                throw TaskFailure(.invalidInput, "Please specify the exact argument.")
            }
            return value
        }
        func path(_ value: String?) throws -> String {
            let name = try literal(value)
            // A basename inside a missing path is not a separate user-supplied filename.
            let pattern = #"(?:^|[\s"'\x60])"# + NSRegularExpression.escapedPattern(for: name) + #"(?=$|[\s"'\x60,;!?]|\.(?:\s|$))"#
            guard context.request.text.range(of: pattern, options: .regularExpression) != nil,
                  !name.hasPrefix("/"), !name.hasPrefix("~"), !name.split(separator: "/").contains(".."),
                  PathScope.contains(root, CanonicalPath.resolved(name, relativeTo: root)) else {
                throw TaskFailure(.invalidInput, "Please specify the complete relative path.")
            }
            return name
        }

        switch op {
        case .filename, .contents:
            let query = try literal(request.query)
            let scope = request.folder ?? "."
            guard folders.contains(scope) else { throw TaskFailure(.invalidInput, "Unknown search folder.") }
            await context.progress("Search \(scope) for \(query)", kind: .tool)
            let found = try await context.invoke(SearchFilesTool(), .init(
                root: CanonicalPath.resolved(scope, relativeTo: root), query: query,
                mode: op == .filename ? .names : .contents, limit: 20))
            let paths = Set(found.value.matches.map { scope == "." ? $0.path : scope + "/" + $0.path })
            let answer = paths.isEmpty ? "No matches in the files searched." : paths.sorted().joined(separator: "\n")
            return TaskResult(status: found.value.incomplete ? .partial : .completed, value: .text(answer),
                              warnings: found.warnings, sources: found.sources)
        case .fetch, .webSearch:
            throw TaskFailure(.networkUnavailable, "This session is offline. Web search has no provider.")
        case .other:
            throw TaskFailure(.unsupportedCapability, "Outside this experiment.")
        case .move, .copy, .replace:
            let name = try path(request.source)
            let source = try await resolve(name, context)
            if op == .replace {
                let old = try literal(request.query)
                let new = try literal(request.replacement)
                let snapshot = try await context.invoke(ReadFileTool(), .init(path: source, maxBytes: 65_536))
                guard old != new, !snapshot.value.truncated, snapshot.value.text.components(separatedBy: old).count == 2 else {
                    throw TaskFailure(.invalidInput, "Please specify one unique replacement.")
                }
                let changed = try await context.invoke(ReplaceTextTool(), .init(path: source, find: old, replacement: new,
                                                                               expectedDigest: snapshot.value.digest))
                return .completed(.text("Replaced \(old) with \(new) in \(name)."), sources: changed.sources)
            }
            let target = try path(request.destination)
            let destination = try NewPath.canonical(target, relativeTo: root)
            let isFolder = listing.value.entries.contains { $0.kind == .directory && $0.name == target }
            let final = isFolder ? (destination as NSString).appendingPathComponent((source as NSString).lastPathComponent) : destination
            guard !FileManager.default.fileExists(atPath: final) else { throw TaskFailure(.conflict, "\(target) already exists.") }
            let moved = try await context.invoke(TransferItemTool(), .init(op == .move ? .move : .copy, source: source, destination: final))
            let verb = op == .move ? "Moved" : "Copied"
            return .completed(.text("\(verb) \(name) to \(moved.value.destination.dropFirst(root.count + 1))."), sources: moved.sources)
        }
    }

    // No repair by dropping leading components. A bare name must have a unique match.
    func resolve(_ name: String, _ context: TaskContext) async throws -> String {
        let leaf = (name as NSString).lastPathComponent
        let matches = try await context.invoke(SearchFilesTool(), .init(root: context.workingDirectory, query: leaf, mode: .names))
        let paths = matches.value.matches.filter {
            $0.kind == .file && (name.contains("/") ? $0.path == name : ($0.path as NSString).lastPathComponent == name)
        }.map(\.path)
        guard !matches.value.incomplete else { throw TaskFailure(.invalidInput, "Incomplete search. Please specify a narrower scope.") }
        guard !paths.isEmpty else { throw TaskFailure(.invalidInput, "\(name) not found.") }
        guard paths.count == 1 else { throw TaskFailure(.invalidInput, "Which file did you mean? " + paths.sorted().joined(separator: ", ")) }
        return CanonicalPath.resolved(paths[0], relativeTo: context.workingDirectory)
    }
}
