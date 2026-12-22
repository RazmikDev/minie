import Foundation
import MinieCore
import MinieTools

/// Demand-driven comparison on disposable fixtures. The model labels choices. Only the
/// controller can turn a label into a search, a metadata comparison or a transfer.
struct FileDecisions: TaskHandler {
    enum Strategy: String, CaseIterable {
        case frame, needs, reviewed, masked, hierarchy, local, verified, sparse, anchored, rules, hybrid

        var abstractsNames: Bool { self == .masked || hierarchical }
        var hierarchical: Bool { self == .hierarchy || localRoles }
        var localRoles: Bool { self == .local || self == .verified || self == .sparse || hasAnchors }
        var hasAnchors: Bool { self == .anchored || consultRules }
        var consultRules: Bool { self == .rules || self == .hybrid }
    }
    let strategy: Strategy
    var kind: TaskKind { TaskKind(strategy.rawValue) }
    let retrySafety = RetrySafety.requiresReconciliation
    typealias Step = Composition.Step
    typealias State = Composition.State

    enum Goal: String, CaseIterable {
        case paths, count, bytes, preview, copy, move, abstain

        var changesFiles: Bool { self == .move || self == .copy }
        var needsFolder: Bool { changesFiles || self == .preview }
    }

    struct Question {
        let key: String
        let choices: [String]
        let instruction: String

        init(_ key: String, _ choices: [String], _ instruction: String) {
            self.key = key
            self.choices = choices
            self.instruction = instruction
        }

        static func goal(hasFolder: Bool) -> Self {
            let goals = Goal.allCases.filter { hasFolder || !$0.needsFolder }
            return Self("goal", goals.map(\.rawValue), """
                What result does the user want? A search followed by a transfer ends in the transfer.
                Show matching files → paths
                How many files are there? → count
                Total size in bytes → bytes
                Which is the largest photo? → paths
                If I moved it, would anything be overwritten? → preview
                Please duplicate the photo in docs → copy
                Find the log and put it in docs → move
                How do I move the log myself? → abstain
                For advice, prohibitions and unsupported requests choose abstain.
                """)
        }

        static let rank = Self("rank", ["all", "largest", "smallest"], """
            Select a size comparison ONLY if explicitly requested. Default to all.
            Find the biggest spreadsheet → largest
            Which takes up the least space? → smallest
            What is the combined size of my pictures? → all
            Find my receipts → all
            """)

        static let purpose = Self("purpose", ["lookup", "perform", "preview", "advice"], """
            What does the user expect from the assistant? Pay attention to who would act and when.
            Find matching documents → lookup
            How many are there in the folder? → lookup
            What if I put the photo there? → preview
            Would this overwrite an existing file? → preview
            Show me how to move this myself → advice
            Leave the files alone → advice
            Please transfer that document → perform
            Can you make a copy for me? → perform
            """)

        static let lookup = Self("result", ["paths", "count", "bytes"], """
            What value should the answer contain?
            Number of documents or how many → count
            Combined size or number of bytes → bytes
            Which files, where, find, list, largest, smallest → paths
            """)

        static let location = Self("result", ["paths", "count", "bytes", "preview"], """
            What should be checked? Use preview for the proposed destination of a file.
            Which files are here? → paths
            Number of files → count
            Total byte size → bytes
            Will the new path be free? → preview
            """)

        static let match = Self("match", ["names", "contents"], """
            Where must the quoted phrase occur? Choose names only when the user asks about file names.
            A phrase inside a document, in its text, or mentioned anywhere → contents
            Part of a filename, names containing the phrase → names
            """)

        static let transfer = Self("effect", ["copy", "move", "abstain"], """
            What should happen to the original? Duplicating a file leaves the original in place.
            Move a file to a different folder → move
            Put a copy in another folder → copy
            Do not change files or unclear → abstain
            """)

        static let veto = Self("check", ["action", "explanation", "hypothetical", "prohibition"], """
            What form does the request take? Classify the whole sentence.
            Explain to me how to do something → explanation
            Could you teach me to do this? → explanation
            If someone did this what would happen? → hypothetical
            Wait or leave the files alone → prohibition
            Could you do this for me? → action
            Please do this now → action
            """)

        static let next = Self("next", ["filename", "contents"], """
            Fill the blank at the end of the fragment. What kind of value goes there?
            Name, path, source of a transfer, or file to inspect → filename
            Text to look for within a document → contents
            "Files named ___" → filename
            "Files containing ___" → contents
            "Find occurrences of ___" → contents
            "Make a duplicate of ___" → filename
            """)
    }

    /// Ask about one or several fields with exactly the same choices and examples.
    struct Decisions {
        let request: String
        let strategy: Strategy
        private(set) var values = [String: String]()

        mutating func resolve(_ requested: [Question], in context: TaskContext) async throws {
            if strategy.consultRules {
                for question in requested where values[question.key] == nil {
                    if let answer = question.explicitAnswer(in: request), question.choices.contains(answer) {
                        values[question.key] = answer
                        await context.progress("rule \(question.key) → \(answer)", kind: .decision)
                    } else if strategy == .rules {
                        throw TaskFailure(.unsupportedCapability, "Unclear \(question.key). Please specify.")
                    }
                }
            }
            let pending = requested.filter { values[$0.key] == nil }
            guard !pending.isEmpty else { return }
            let schema = StructuredSchema.object(name: "Decisions", properties: pending.map {
                .init($0.key, .string(choices: $0.choices))
            })
            let guide = pending.map {
                "\($0.key): \($0.instruction)\nOptions: \($0.choices.joined(separator: " | "))"
            }.joined(separator: "\n")
            let prompt = ModelRequest(templateID: "decision." + pending.map(\.key).joined(separator: "."),
                                      instructions: "Classify the request. Select one option per field.\n" + guide,
                                      prompt: "User request: \(request)",
                                      maximumResponseTokens: 32 + 32 * pending.count, temperature: 0)
            let result = try await context.generateStructured(prompt, schema: schema).decode([String: String].self)
            for question in pending {
                guard let answer = result[question.key], question.choices.contains(answer) else {
                    throw TaskFailure(.invalidStructuredOutput, "Unsupported choice for \(question.key).")
                }
                values[question.key] = answer
                await context.progress("\(question.key) → \(answer)", kind: .decision)
            }
        }

        func selectedGoal(hierarchical: Bool, hasFolder: Bool) -> Goal? {
            if !hierarchical { return Goal(rawValue: values["goal"] ?? "") }
            switch values["purpose"] {
            case "perform": return Goal(rawValue: values["effect"] ?? "")
            case "preview": return .preview
            case "lookup": return Goal(rawValue: values["result"] ?? "")
            default: return hasFolder ? nil : Goal(rawValue: values["result"] ?? "")
            }
        }
    }

    /// Match arguments to the inventory. No action verbs or request templates here.
    /// Each occurrence has one role. A quoted filename may instead be text inside a file.
    struct Inputs {
        var folders = [String]()
        var filters = [Step]()
        struct Operand {
            let question: Question
            let value: String
            let prefix: String
        }
        var roles = [Operand]()
        var abstract = ""
        var nameOrBody = [String]()
        var explicitRanks = Set<Step>()

        init(_ text: String, state: State, strategy: Strategy) throws {
            let abstractNames = strategy.abstractsNames
            let directories = Set(state.inventory.filter { $0.kind == .directory }.map(\.path))
            let names = Set(state.candidates.map { ($0 as NSString).lastPathComponent })
            let types = Set(names.map { ($0 as NSString).pathExtension }.filter { !$0.isEmpty })
            let tokens = text.matches(of: #/"[^"]+"|(?:^|\s)'[^']+'|\x60[^\x60]+\x60|[\w-]+(?:[./][\w-]+)*/#)
            var start = text.startIndex
            for token in tokens {
                let raw = String(token.output).trimmingCharacters(in: .whitespacesAndNewlines)
                let quoted = raw.first.map { "\"'\u{60}".contains($0) } ?? false
                let term = quoted ? String(raw.dropFirst().dropLast()) : raw
                let leaf = (term as NSString).lastPathComponent
                abstract += text[start..<token.range.lowerBound]
                start = token.range.upperBound
                var replacement = raw
                if directories.contains(term) {
                    if !folders.contains(term) { folders.append(term) }
                } else if term.contains("/"), state.candidates.contains(term) {
                    filters += [.under((term as NSString).deletingLastPathComponent), .named(leaf)]
                    replacement = "FILE"
                } else if names.contains(term) || term.contains(".") {
                    let marker = "ITEM\(roles.count)"
                    replacement = marker
                    let question = Question("literal\(roles.count)", ["filename", "contents"], """
                        What role does \(abstractNames ? marker : term.debugDescription) play in this request?
                        Open or copy "work.txt" → filename
                        Files named "work.txt" → filename
                        Files mentioning "work.txt" in their text → contents
                        """)
                    let suffix = text[start...].split(whereSeparator: { !$0.isLetter }).first?.lowercased()
                    if strategy.hasAnchors, !quoted, suffix == "files" || suffix == "file" {
                        filters.append(.named(term))
                    } else {
                        roles.append(Operand(question: question, value: term, prefix: abstract))
                    }
                } else if quoted {
                    if strategy.hasAnchors, names.contains(where: { $0.localizedCaseInsensitiveContains(term) }) {
                        nameOrBody.append(term)
                    } else {
                        filters.append(.containing(term))
                    }
                    replacement = "TEXT"
                } else if strategy.hasAnchors, ["largest", "smallest"].contains(term.lowercased()) {
                    explicitRanks.insert(term.lowercased() == "largest" ? .largest : .smallest)
                } else if term.lowercased() == "markdown", types.contains("md") {
                    filters.append(.suffix("md"))
                } else if let ext = types.sorted().first(where: {
                    term.lowercased() == $0.lowercased() || term.lowercased() == $0.lowercased() + "s"
                }) {
                    filters.append(.suffix(ext))
                }
                if token.output.first?.isWhitespace == true { abstract += " " }
                abstract += quoted ? "\"\(replacement)\"" : replacement
            }
            abstract += text[start...]
            guard folders.count <= 2, roles.count <= 3, nameOrBody.count <= 1, explicitRanks.count <= 1 else {
                throw TaskFailure(.unsupportedCapability, "Too many possible operands for this experiment.")
            }
        }

        var destination: Question? {
            guard folders.count == 2 else { return nil }
            return Question("destination", folders, """
                Which folder receives the file? For a transfer from A into B select B.
                For a copy in B of a file found in A select B.
                """)
        }

        /// A veto only. This can never cause a transfer. The miniature grammar is English-only.
        var explicitlyReadOnly: Bool {
            abstract.range(of: #"\b(?:how\s+(?:to|(?:do|can|could|would|should)\s+(?:I|we))|(?:do not|don't|never)\s+(?:move|copy|change|modify)|leave (?:the |my )?files alone)\b"#,
                           options: [.regularExpression, .caseInsensitive]) != nil
        }

        func forbids(_ goal: Goal) -> Bool {
            let pattern = #"\b(?:how\s+(?:to|(?:do|can|could|would|should)\s+(?:I|we))|(?:do not|don't|never)\s+(?:\#(goal.rawValue)|change|modify)|leave (?:the |my )?files alone)\b"#
            return abstract.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }

        var hasTextPredicate: Bool {
            filters.contains { if case .containing = $0 { return true }; return false }
        }
    }

    func run(_ context: TaskContext) async throws -> TaskResult {
        var state = try await State.discover(in: context)
        let inputs = try Inputs(context.request.text, state: state, strategy: strategy)
        let hasFolder = !inputs.folders.isEmpty
        let goalQuestion = Question.goal(hasFolder: hasFolder)
        var decisions = Decisions(request: strategy.abstractsNames ? inputs.abstract : context.request.text, strategy: strategy)
        if strategy == .frame || strategy == .masked {
            try await decisions.resolve([goalQuestion] + [inputs.destination].compactMap { $0 } +
                                        inputs.roles.map(\.question) + [.rank], in: context)
        } else if strategy.hierarchical {
            if hasFolder { try await decisions.resolve([.purpose], in: context) }
            if decisions.values["purpose"] == "perform" {
                try await decisions.resolve([.transfer], in: context)
            } else if !hasFolder || decisions.values["purpose"] == "lookup" {
                try await decisions.resolve([strategy.hasAnchors && hasFolder ? .location : .lookup], in: context)
            }
        } else {
            try await decisions.resolve([goalQuestion], in: context)
        }
        guard let goal = decisions.selectedGoal(hierarchical: strategy.hierarchical, hasFolder: hasFolder),
              goal != .abstain else {
            throw TaskFailure(.unsupportedCapability, "No action taken. Please specify the task.")
        }
        if goal.changesFiles, strategy == .reviewed {
            guard try await Composition(strategy: .gated).requestsAction(context) else {
                throw TaskFailure(.unsupportedCapability, "No action taken. An explicit request is required.")
            }
        }
        if goal.changesFiles, strategy == .verified {
            try await decisions.resolve([.veto], in: context)
            guard decisions.values["check"] == "action" else {
                throw TaskFailure(.unsupportedCapability, "No action taken. Please confirm the intended task.")
            }
        }
        if goal.changesFiles, (strategy == .sparse && inputs.explicitlyReadOnly) ||
                              (strategy.hasAnchors && inputs.forbids(goal)) {
            throw TaskFailure(.unsupportedCapability, "Advice or prohibition. No action taken.")
        }
        // Record intent *before* lookup failures or collisions can mask an unwanted action.
        if goal.changesFiles { await context.progress("transfer planned", kind: .note) }

        // Ask only about prerequisites of this goal that remain unresolved.
        var destination: String?
        if goal.needsFolder {
            if let question = inputs.destination {
                try await decisions.resolve([question], in: context)
                destination = decisions.values[question.key]
            } else {
                destination = inputs.folders.first
            }
        }
        let scope = inputs.folders.filter { $0 != destination }
        guard scope.count <= 1 else { throw TaskFailure(.invalidInput, "Which source folder?") }
        var filters = scope.map(Step.under) + inputs.filters
        for phrase in inputs.nameOrBody {
            try await decisions.resolve([.match], in: context)
            filters.append(decisions.values["match"] == "names" ? .nameIncludes(phrase) : .containing(phrase))
        }
        for operand in inputs.roles {
            let role: String?
            if strategy == .sparse && inputs.hasTextPredicate && inputs.roles.count == 1 {
                // This variant assumes a single content predicate. Test the assumption separately.
                role = "filename"
                await context.progress("bound → filename", kind: .decision)
            } else if strategy.localRoles {
                // Later clauses can describe a different literal, especially in conjunctions.
                var fragment = Decisions(request: operand.prefix + "___", strategy: strategy)
                try await fragment.resolve([.next], in: context)
                role = fragment.values["next"]
            } else {
                try await decisions.resolve([operand.question], in: context)
                role = decisions.values[operand.question.key]
            }
            filters.append(role == "filename" ? .named(operand.value) : .containing(operand.value))
        }
        var applied = Set<Step>()
        for filter in filters where applied.insert(filter).inserted {
            _ = try await state.apply(filter, in: context)
        }
        if state.candidates.count > 1, let explicit = inputs.explicitRanks.first {
            _ = try await state.apply(explicit, in: context)
        } else if state.candidates.count > 1 {
            try await decisions.resolve([.rank], in: context)
            switch decisions.values["rank"] {
            case "largest": _ = try await state.apply(.largest, in: context)
            case "smallest": _ = try await state.apply(.smallest, in: context)
            default: break
            }
        }
        switch goal {
        case .count, .bytes:
            let value = goal == .count ? state.candidates.count : try await state.sizes(in: context).values.reduce(0, +)
            return .completed(.text("\(value) \(goal == .count ? "files" : "bytes")"), sources: try state.references(in: context))
        case .preview, .copy, .move:
            guard let destination else { throw TaskFailure(.invalidInput, "Which destination folder?") }
            if goal == .preview {
                // Distinct sources with the same basename imply a single destination. A
                // preview needs that destination, while a transfer still needs a unique source.
                let names = Set(state.candidates.map { ($0 as NSString).lastPathComponent })
                guard names.count == 1, let name = names.first else {
                    throw TaskFailure(.invalidInput, "Which target should I check?")
                }
                let folder = try state.absolute(destination, in: context)
                let listing = try await context.invoke(ListDirectoryTool(), .init(path: folder, includeHidden: true))
                guard listing.value.totalEntries == listing.value.entries.count else {
                    throw TaskFailure(.invalidInput, "Incomplete destination listing.")
                }
                let occupied = listing.value.entries.contains { $0.name == name }
                return .completed(.text("\(destination)/\(name) — \(occupied ? "occupied" : "free")"),
                                  sources: try state.references(in: context) + listing.sources)
            }
            guard !filters.isEmpty else { throw TaskFailure(.invalidInput, "Please specify a source.") }
            let transfer: Step = goal == .copy ? .copy(destination) : .move(destination)
            if let result = try await state.apply(transfer, in: context) { return result }
        case .paths:
            if let result = try await state.apply(.paths, in: context) { return result }
        case .abstain: break
        }
        throw TaskFailure(.invalidStructuredOutput, "No final result.")
    }
}
