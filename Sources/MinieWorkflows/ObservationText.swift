import Foundation
import MinieTools

/// Renders tool outputs as compact, model-readable text: numbered file lines the model can cite, search matches
/// grouped by file with definitions first, and truncation notes that say how to continue.
enum ObservationText {
    /// Read output with real line numbers, so subagents and answers can cite `file:Lnn`.
    static func read(_ file: ReadFileTool.Output) -> String {
        var text = file.path
        if let lines = file.lines { text += " (lines \(lines.lowerBound)-\(lines.upperBound) of \(file.totalLines))" }
        let first = file.lines?.lowerBound ?? 1
        let numbered = file.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { "\(first + $0.offset)| \($0.element)" }
        text += ":\n" + numbered.joined(separator: "\n")
        if file.truncated {
            // Bounded continuation (spec §13.1): the model can ask for the rest instead of hitting a dead end.
            let next = file.lines.map { $0.upperBound + 1 }
            text += next.map { "\n[truncated; to continue call read_file again with query \"from line \($0)\"]" } ?? "\n[truncated]"
        }
        return text
    }

    /// A line number in a `read_file` query ("from line 120", "120").
    static func startLine(in query: String) -> Int? {
        guard let match = query.range(of: #"\d+"#, options: .regularExpression), let line = Int(query[match]), line > 1 else { return nil }
        return line
    }

    static func listing(_ output: ListDirectoryTool.Output) -> String {
        "\(output.path) contains \(output.totalEntries) item(s):\n" + output.entries.map(\.displayName).joined(separator: "\n")
    }

    /// Search results grouped by file: files whose lines define `query` (e.g. "actor Dispatcher") first, then
    /// source code, then other files, so a short list surfaces the most relevant places.
    static func matches(_ output: SearchFilesTool.Output, query: String, linesPerFile: Int = 5, mostRelevantFirst: Bool = false) -> String {
        guard !output.matches.isEmpty else {
            return "No matches for \(query.debugDescription) under \(output.root) (\(output.scannedFiles) files scanned)."
        }
        var text = "\(output.matches.count) match(es) under \(output.root)\(mostRelevantFirst ? ", most relevant first" : ""):\n"
        text += grouped(output.matches, query: query, linesPerFile: linesPerFile)
        if let reason = output.incompleteReason { text += "\n[incomplete: \(reason)]" }
        return text
    }

    private static func grouped(_ matches: [SearchFilesTool.Match], query: String, linesPerFile: Int) -> String {
        func isDefinition(_ match: SearchFilesTool.Match) -> Bool { Self.isDefinition(match, query: query) }
        var order: [String] = []
        var byFile: [String: [SearchFilesTool.Match]] = [:]
        for match in matches {
            if byFile[match.path] == nil { order.append(match.path) }
            byFile[match.path, default: []].append(match)
        }
        func rank(_ path: String) -> Int {
            if byFile[path]!.contains(where: isDefinition) { return 0 }
            return isCode(path) ? 1 : 2
        }
        let files = order.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        return files.map { path in
            let lines = byFile[path]!.sorted { isDefinition($0) && !isDefinition($1) }.prefix(linesPerFile)
            let details = lines.compactMap { match in match.line.map { "  \($0): \(match.text ?? "")" } }
            let marker = rank(path) == 0 ? " [defines \(query)]" : ""
            return ([path + marker] + details).joined(separator: "\n")
        }.joined(separator: "\n")
    }

    static let codeExtensions: Set<String> = ["swift", "m", "mm", "c", "h", "cpp", "hpp", "rs", "go", "py", "js", "ts", "tsx", "kt", "java", "rb"]

    static func isCode(_ path: String) -> Bool {
        codeExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    private static let definitionPattern = #"\b(actor|class|struct|enum|protocol|extension|func|typealias|def|interface|type|fn)\s+"#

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

    static func gitDiff(_ output: GitTool.Output, staged: Bool) -> String {
        let text = output.text.isEmpty ? "No \(staged ? "staged" : "unstaged") changes." : output.text
        return "\(staged ? "Staged" : "Unstaged") changes in \(output.repository):\n" + text
    }

    /// Git status in words, grouped by area and kind of change ("Staged, deleted (3): a, b, c"), so neither the
    /// model nor a reader has to decode porcelain letters. A condensed paraphrase of the letter form turned deleted
    /// and renamed files into "created" ones; this form is compact enough to be shown whole instead.
    static func gitStatus(_ status: GitStatus, repository: String) -> String {
        var lines = ["Repository \((repository as NSString).lastPathComponent) on branch \(status.branch ?? "(detached HEAD)")"
            + (status.upstream.map { ", tracking \($0) (\(status.ahead) ahead, \(status.behind) behind)" } ?? "")]
        if status.isClean { lines.append("Working tree clean: nothing staged, modified or untracked.") }
        func groups(_ area: String, _ entries: [GitStatus.Entry], code: (GitStatus.Entry) -> String) {
            var order: [String] = []
            var paths: [String: [String]] = [:]
            for entry in entries {
                let kind = changeName(code(entry))
                if paths[kind] == nil { order.append(kind) }
                paths[kind, default: []].append(entry.path)
            }
            for kind in order {
                let list = paths[kind] ?? []
                lines.append("\(area), \(kind) (\(list.count)): " + list.joined(separator: ", "))
            }
        }
        groups("Staged", status.staged) { $0.staged }
        groups("Not staged", status.unstaged) { $0.unstaged }
        if !status.conflicted.isEmpty { lines.append("Conflicted (\(status.conflicted.count)): " + status.conflicted.joined(separator: ", ")) }
        if !status.untracked.isEmpty {
            let shown = status.untracked.prefix(50)
            lines.append("Untracked, new and not added (\(status.untracked.count)): " + shown.joined(separator: ", ")
                + (status.untracked.count > shown.count ? ", and \(status.untracked.count - shown.count) more" : ""))
        }
        return lines.joined(separator: "\n")
    }

    /// Porcelain status letters in words.
    static func changeName(_ code: String) -> String {
        switch code {
        case "M": "modified"
        case "A": "added"
        case "D": "deleted"
        case "R": "renamed"
        case "C": "copied"
        case "T": "type changed"
        case "U": "unmerged"
        default: "changed (\(code))"
        }
    }

    static func gitLog(_ output: GitTool.Output) -> String {
        "Recent commits (hash, author, date, subject):\n" + output.text
    }

    /// "$ program args   (in folder, exit status N)", then the captured output.
    static func command(_ command: [String], in directory: String, output: ProcessOutput) -> String {
        self.command(line: ShellQuoting.render(command), in: directory, output: output)
    }

    /// The same for a shell command line, shown as written.
    static func command(line: String, in directory: String, output: ProcessOutput) -> String {
        let status = output.exitStatus.map { "exit status \($0)" } ?? "terminated by signal \(output.terminatingSignal ?? 0)"
        var text = "$ \(line)   (in \(directory), \(status))\n"
        text += output.stdout.isEmpty ? "[no output]\n" : output.stdout
        if !output.stderr.isEmpty { text += "\n[stderr]\n" + output.stderr }
        if output.stdoutTruncated || output.stderrTruncated { text += "\n[output truncated]" }
        return text
    }

    /// Title, address and text of a web page, then its links; the text is clipped first so the links survive.
    static func page(_ page: WebPage, limit: Int) -> String {
        var header = page.title.map { "\($0)\n" } ?? ""
        header += page.url + (page.status.map { $0 == 200 ? "" : " (HTTP \($0))" } ?? "") + "\n"
        if page.needsJavaScript { header += "(This page needs JavaScript for its content; open_page reads it in Safari.)\n" }
        let links = page.links.prefix(15).map { "- \($0.text) → \($0.url)" }.joined(separator: "\n")
        let footer = links.isEmpty ? "" : "\n\nLinks:\n" + links
        let room = max(limit - header.utf8.count - footer.utf8.count, limit / 2)
        let body = page.text.isEmpty ? "[no text]" : page.text.clipped(to: room)
        return header + "\n" + body + (page.truncated ? "\n[page truncated]" : "") + footer
    }
}
