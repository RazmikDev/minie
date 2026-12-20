import Foundation
import MinieCore
import MinieTools

/// Deterministic orientation before the first reasoning round (ADR-0004): the current folder's listing, a search
/// for the names the goal spells out, and a read of a found definition. The small model invents paths far less
/// when it sees real names.
struct Grounding {
    /// Standard user folders a request may name ("my Downloads folder").
    fileprivate static let knownFolders = ["Downloads", "Desktop", "Documents", "Pictures", "Music", "Movies", "Public", "Library"]

    private static func knownFolder(in request: String) -> String? {
        let words = Set(request.split(whereSeparator: { !$0.isLetter }).map { $0.lowercased() })
        return knownFolders.first { words.contains($0.lowercased()) }.map { "~/\($0)" }
    }

    /// Where a searched-for name is declared.
    private struct Definition {
        var path: String
        var line: Int
    }

    /// What a pre-search found: the rendered matches and the best definition site.
    private struct SearchResult {
        var observed: ToolRunner.Observed
        var definition: Definition?
    }

    let tools: ToolRunner
    let children: ChildActors
    /// Bytes the whole scratchpad may hold; grounding uses bounded shares of it.
    let observationBudget: Int

    /// Orientation listing, pre-search for the names the goal spells out, and a read of a found definition, all
    /// recorded into `scratchpad`.
    func run(goal: String, into scratchpad: inout Scratchpad) async {
        // Deterministic first observation: the small model invents paths far less when it sees real names.
        let orientation = ToolCall(tool: .listDirectory, path: Self.knownFolder(in: goal) ?? ".")
        // A worker may explicitly fetch the same directory with its full tool budget.
        // The shorter orientation should not consume that first model-directed call.
        scratchpad.record(orientation, await tools.attempt(orientation, limit: min(1_500, observationBudget / 4)), grounding: true)

        var definition: Definition?
        // Tool names and the vocabulary of other tool groups ("run_command", "Git", "version") say which tool to use,
        // not what to find: searching for them filled a Git question with unrelated files.
        for term in SearchTerms.extract(goal).filter({ !ToolGroup.isToolVocabulary($0.text) }).prefix(3) {
            if !term.isFileName, let entry = localEntry(named: term.text) {
                // A term naming an entry of the current folder ("Documentation") is covered by listing, not searching.
                let listing = ToolCall(tool: .listDirectory, path: entry.path)
                if entry.isFolder, scratchpad.admit(listing) {
                    await tools.context.progress(listing.progressMessage, kind: .tool)
                    let attempt = await tools.attempt(listing, limit: 1_500)
                    if case .success = attempt { scratchpad.record(listing, attempt) }
                }
                continue
            }
            let search = ToolCall(tool: term.isFileName ? .searchNames : .searchContents, path: ".", query: term.text)
            guard scratchpad.admit(search) else { continue }
            await tools.context.progress(search.progressMessage, kind: .tool)
            if let found = try? await self.search(term, limit: min(2_500, (observationBudget - scratchpad.usedBytes) / 2)) {
                definition = definition ?? found.definition
                scratchpad.record(search, .success(tools.labeled(found.observed, for: search)))
            }
        }
        // Read the definition site: questions like "what does ToolRunner.resolve repair" need its body.
        if let definition {
            let read = ToolCall(tool: .readFile, path: definition.path)
            let limit = await children.rawLimit(share: (observationBudget - scratchpad.usedBytes) * 2 / 3)
            if limit > 800 {
                await tools.context.progress("Reading \((definition.path as NSString).lastPathComponent) from line \(definition.line)", kind: .tool)
                if let observed = try? await tools.read(definition.path, from: max(1, definition.line - 3), maxBytes: limit) {
                    scratchpad.record(read, .success(tools.labeled(observed, for: read)))
                    _ = scratchpad.admit(read)
                }
            }
        }
        await children.condense(&scratchpad, goal: goal)
    }

    /// Whether `term` names an entry of the current folder ("Documentation"). Returns its path and whether it is a folder.
    private func localEntry(named term: String) -> (path: String, isFolder: Bool)? {
        var isFolder: ObjCBool = false
        let path = (tools.workingDirectory as NSString).appendingPathComponent(term)
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { return nil }
        return ("./" + term, isFolder.boolValue)
    }

    /// Pre-search collects many matches, ranks definitions first, then clips, so the relevant place survives.
    private func search(_ term: SearchTerms.Term, limit: Int) async throws -> SearchResult {
        let root = CanonicalPath.resolved(".", relativeTo: tools.workingDirectory)
        let mode: SearchFilesTool.Mode = term.isFileName ? .names : .contents
        let outcome = try await tools.context.invoke(SearchFilesTool(), .init(root: root, query: term.text, mode: mode, limit: 300))
        let output = outcome.value
        let text = ObservationText.matches(output, query: term.text, linesPerFile: 2, mostRelevantFirst: true)
        guard !output.matches.isEmpty else {
            return SearchResult(observed: .init(text: text, sources: []), definition: nil)
        }
        let definition = Self.bestDefinition(in: output, query: term.text).flatMap { match in
            match.line.map { Definition(path: (output.root as NSString).appendingPathComponent(match.path), line: $0) }
        }
        return SearchResult(observed: .init(text: text.clipped(to: limit), sources: outcome.sources), definition: definition)
    }

    /// Prefer a definition in source code named after the query, then any non-test code, then any code, then
    /// prose that happens to read like one ("`actor Dispatcher` owns …").
    private static func bestDefinition(in output: SearchFilesTool.Output, query: String) -> SearchFilesTool.Match? {
        let definitions = output.matches.filter { ObservationText.isDefinition($0, query: query) }
        func isTest(_ match: SearchFilesTool.Match) -> Bool { match.path.range(of: "test", options: .caseInsensitive) != nil }
        func isNamedAfter(_ match: SearchFilesTool.Match) -> Bool {
            ((match.path as NSString).lastPathComponent as NSString).deletingPathExtension == query
        }
        return definitions.first { ObservationText.isCode($0.path) && isNamedAfter($0) }
            ?? definitions.first { ObservationText.isCode($0.path) && !isTest($0) }
            ?? definitions.first { ObservationText.isCode($0.path) }
            ?? definitions.first
    }
}

/// Extracts terms a request names explicitly: quoted text, identifiers (CamelCase, snake_case, dotted names),
/// file names, and capitalized words that are not at the start of a sentence.
enum SearchTerms {
    struct Term: Hashable {
        var text: String
        var isFileName: Bool
    }

    private static let commonCapitalized: Set<String> = Set([
        "I", "Mac", "Minie", "Swift", "Apple", "What", "Which", "Where", "Who", "How", "Why", "When", "Find", "Show",
        "List", "Please", "The", "A", "An", "Is", "Are", "Does", "Do", "Can", "Could", "Tell", "Give", "Read",
    ]).union(Grounding.knownFolders).union(calendarNames)

    /// Weekday and month names: a goal with a resolved date ("Monday, 28 September 2026") names no identifier, and
    /// searching the folder for "Monday" and "September" found only noise.
    private static let calendarNames: Set<String> = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return Set(calendar.weekdaySymbols + calendar.shortWeekdaySymbols + calendar.monthSymbols + calendar.shortMonthSymbols)
    }()

    private static let fileNamePattern = #"^[\w-]+\.[A-Za-z0-9]{1,5}$"#

    static func extract(_ request: String) -> [Term] {
        var terms: [Term] = []
        func add(_ text: String) {
            let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: " .,;:!?()[]{}"))
            guard trimmed.count >= 3, !terms.contains(where: { $0.text == trimmed }) else { return }
            terms.append(Term(text: trimmed, isFileName: trimmed.range(of: fileNamePattern, options: .regularExpression) != nil))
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
            let isFileName = word.range(of: fileNamePattern, options: .regularExpression) != nil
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
