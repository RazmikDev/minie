import Foundation
import MinieCore
import MinieTools

/// A read-only file location question with an explicit literal and at most one relative scope.
/// The thinker has already decided to look something up. Preserve the user's literal and render the
/// search tool's paths directly, without passing filenames or matching file contents through a model.
struct FileLookup: Codable, Hashable, Sendable {
    enum Match: String, Codable, Sendable { case exact, substring, glob, contents }

    let match: Match
    let query: String
    let folder: String

    /// Match the entire request so a second task, qualifier or unresolved reference stays with the
    /// general agent. Only a request for paths can follow the search itself.
    private static let patterns: [(Match, NSRegularExpression)] = {
        let paths = #"(?:(?:the|its|their) )?(?:(?:workspace-)?relative |matching )?(?:file )?paths?"#
        let ask = #"(?:which|what|find|locate|list|show(?: me)?|i want) (?:\#(paths) (?:of|for) )?(?:all )?(?:the )?"#
        let literal = #"(?<literal>"[^"]+"|'[^']+'|\x60[^\x60]+\x60|[\w*-]+(?:\.[\w*-]+)*)"#
        let scope = #"(?:(?:this|the current) (?:folder|directory)|[\w-]+(?:/[\w-]+)*)"#
        let prefix = #"^(?:please )?(?:(?:only )?(?:in|under) (?<leading>\#(scope))(?: only)?, +)?"#
        let suffix = #"(?: (?:in|under) (?<trailing>\#(scope)))?(?:(?:[.?,] +| and )(?:give|show|return|list) \#(paths))?[.?!]?$"#
        let forms: [(Match, String)] = [
            (.exact, ask + #"files? (?:named|called|whose name is(?: exactly)?) "# + literal),
            (.exact, ask + literal + " by name"),
            (.substring, ask + "files? with " + literal + #" in (?:the |their )?(?:file ?)?names?"#),
            (.glob, ask + #"(?:files?|paths?) match(?:ing)? "# + literal),
            (.glob, ask + #"(?<literal>[\w*?-]*\*[\w*?.-]*) files?"#),
            (.contents, ask + #"(?:files?|documents?) (?:that )?(?:contain(?:s|ing)?|mention(?:s|ing)?) (?:the (?:phrase|text|string) )?"# + literal + #"(?: in (?:its|their) text)?"#),
            (.contents, #"(?:search|look inside) (?:the )?(?:files|documents) for "# + literal),
            (.contents, "where does " + literal + #" (?:appear|occur)(?=.*\b(?:files?|paths?)\b)"#),
        ]
        return forms.map { ($0, try! NSRegularExpression(pattern: prefix + $1 + suffix, options: .caseInsensitive)) }
    }()

    static func parse(_ message: String) -> Self? {
        let text = message.trimmed
        guard text.count <= 512, !text.contains("://"), !text.contains(where: \.isNewline) else { return nil }
        for (match, pattern) in patterns {
            guard let found = pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(found.range(withName: "literal"), in: text) else { continue }
            let scopes = ["leading", "trailing"].compactMap { Range(found.range(withName: $0), in: text).map { String(text[$0]) } }
            guard scopes.count <= 1 else { return nil }
            let folder = scopes.first.flatMap { $0.contains(" ") ? nil : $0 } ?? "."
            let raw = text[range]
            let quoted = raw.first.map { "\"'\u{60}".contains($0) } ?? false
            let query = quoted ? String(raw.dropFirst().dropLast()) : String(raw)
            let references = ["it", "that", "this", "those", "these", "them", "there", "here"]
            guard !query.trimmed.isEmpty, query.trimmed == query, quoted || !references.contains(query.lowercased()),
                  !references.contains(folder.lowercased()), match == .contents || !query.contains("/") else { return nil }
            // The name search tool auto-detects globs. Never broaden a literal name containing a wildcard.
            if match != .contents, query.contains(where: { "*?[".contains($0) }) != (match == .glob) { return nil }
            return Self(match: match, query: query, folder: folder)
        }
        return nil
    }

    func run(in context: TaskContext, contextUse: ContextUse? = nil) async -> ActorOutcome<Reply> {
        let root = CanonicalPath.resolved(folder, relativeTo: context.workingDirectory)
        let call = ToolCall(tool: match == .contents ? .searchContents : .searchNames, path: folder, query: query)
        func answer(_ text: String, report: WorkReport, sources: [SourceReference] = [], warnings: [TaskWarning] = []) -> ActorOutcome<Reply> {
            let memory = "Looked up: \(call.signature)\n" + report.forReply(limit: 600, changeAsked: false)
            return ActorOutcome(value: Reply(text, memory: memory, report: report, contextUse: contextUse),
                                status: report.status.completion, warnings: warnings, sources: sources)
        }
        do {
            guard PathScope.contains(context.workingDirectory, root) else {
                throw TaskFailure(.permissionDenied, "The search folder resolves outside this workspace.")
            }
            await context.progress(call.progressMessage, kind: .tool)
            let result = try await context.invoke(SearchFilesTool(), .init(
                root: root, query: query, mode: match == .contents ? .contents : .names, limit: 20))
            let output = result.value
            // Name searches also find folders, symlinks and substring matches. Filter the citations too.
            let hits = Set(output.matches.filter {
                $0.kind == .file && (match != .exact || ($0.path as NSString).lastPathComponent == query)
            }.map(\.path))
            let identities = Set(hits.map { (output.root as NSString).appendingPathComponent($0) })
            let sources = result.sources.filter { identities.contains($0.identity) }
            let paths = hits.sorted().map { folder == "." ? $0 : "\(folder)/\($0)" }
            var warnings = result.warnings
            if !output.skippedDirectories.isEmpty {
                warnings.append(TaskWarning("skippedDirectories", "Skipped build, cache or metadata folders including \(output.skippedDirectories.prefix(3).joined(separator: ", "))."))
            }
            if output.skippedBinaryOrLarge > 0 {
                warnings.append(TaskWarning("skippedFiles", "Skipped \(output.skippedBinaryOrLarge) binary, large or unreadable file(s)."))
            }
            let empty = paths.isEmpty ? "No matches in the files searched." : nil
            let report = WorkReport(status: output.incomplete ? .partial : .done, conclusion: empty,
                                    findings: paths.map { Finding($0, source: $0) }, problems: warnings.map(\.message))
            let lines = empty.map { [$0] } ?? paths
            return answer((lines + report.problems).joined(separator: "\n"), report: report, sources: sources, warnings: warnings)
        } catch {
            let failure = error as? TaskFailure ?? TaskFailure(.toolExecutionFailed, "File search was interrupted.")
            return answer(failure.message, report: WorkReport(status: .failed, problems: [failure.message]),
                          warnings: [TaskWarning(failure.code.rawValue, failure.message)])
        }
    }
}
