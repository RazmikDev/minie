import Foundation
import MinieCore

/// One thing the worker learned: a tool call's rendered output, or a sub-worker's compact report.
struct Observation {
    enum Origin {
        case call(ToolCall)
        /// A subtask handed to a fresh worker, shown under its label.
        case subtask(label: String)
    }

    var origin: Origin
    var text: String
    /// The model's thought for the round that produced this observation, if any.
    var thought: String?
    /// Facts an extractor kept from a large output; `text` then holds their record lines.
    var facts: [Finding]?
    /// Default source for facts from this observation (a path or tool name).
    var source: String?
    var failed = false
    /// Permission refusal or a failed file change. Stop dependent actions and report a partial result.
    var blocked = false
    /// Changes and problems reported by a sub-worker.
    var changes: [String] = []
    var problems: [String] = []
    /// Deterministic orientation the harness gathered (the current-folder listing): it grounds the model's
    /// paths but is not an answer, so it stays out of the report unless nothing else was found.
    var grounding = false

    var call: ToolCall? {
        if case .call(let call) = origin { return call }
        return nil
    }

    var name: String {
        switch origin {
        case .call(let call): call.signature
        case .subtask(let label): label
        }
    }

    /// A raw tool output large enough to be worth an extractor and not yet condensed.
    var needsCondensing: Bool {
        facts == nil && call != nil && !failed && !isStructured && text.utf8.count > Scratchpad.condenseThreshold
    }

    /// Output that is already a compact, exact rendering (`git status`, which names each change in words, and
    /// `list_tools`, which says what this session blocks): a paraphrase could only lose its meaning, so it is kept
    /// whole rather than condensed into loose facts. A condensed status once turned deleted and renamed files into
    /// "created" ones.
    fileprivate var isStructured: Bool {
        call?.gitSubcommand == "status" || call?.tool == .listTools
    }
}

/// The worker's working memory: observations in order, the sources they cite, the warnings raised along the way,
/// and the calls already made. Bounded by compaction; rendered as the step prompt's data blocks and, at the end,
/// as the `WorkReport`.
struct Scratchpad {
    /// Outputs larger than this go to an extractor (when the budget allows).
    static let condenseThreshold = 1_200

    private(set) var observations: [Observation] = []
    private(set) var sources: [SourceReference] = []
    private(set) var warnings: [TaskWarning] = []
    private var stopReason: String?
    private var seen: Set<String> = []
    /// Calls that failed or exited non-zero: repeating one unchanged cannot help, so it goes back to the model.
    private var failures: Set<String> = []
    /// Calls the vetting gate refused so far.
    private(set) var rejections = 0

    /// Records a refused call as a failed observation, so the model reads the reason and the report lists it.
    mutating func reject(_ rejection: CallVetting.Rejection, thought: String?) {
        rejections += 1
        observations.append(Observation(origin: .call(rejection.call), text: "Not run: \(rejection.reason).", thought: thought, failed: true))
    }

    var usedBytes: Int { observations.reduce(0) { $0 + $1.text.utf8.count } }

    /// Registers a call about to run; false when the same call was already made.
    mutating func admit(_ call: ToolCall) -> Bool {
        seen.insert(call.dedupeKey).inserted
    }

    /// Whether `call` was made before and failed.
    func failedBefore(_ call: ToolCall) -> Bool {
        failures.contains(call.dedupeKey)
    }

    mutating func record(_ call: ToolCall, _ attempt: ToolRunner.Attempt, thought: String? = nil, grounding: Bool = false) {
        switch attempt {
        case .success(let observed):
            observations.append(Observation(origin: .call(call), text: observed.text, thought: thought, source: observed.source,
                                            problems: observed.problem.map { [$0] } ?? [], grounding: grounding))
            sources += observed.sources
            if observed.failed { failures.insert(call.dedupeKey) }
        case .failure(let failure):
            failures.insert(call.dedupeKey)
            let blocked = failure.code == .permissionRequired || failure.code == .permissionDenied || call.tool.changesFiles
            observations.append(Observation(origin: .call(call), text: "Not available: \(failure.message)", thought: thought, failed: true, blocked: blocked))
            warnings.append(TaskWarning(failure.code.rawValue, failure.message))
        }
    }

    mutating func append(contentsOf more: [Observation]) {
        observations += more
    }

    mutating func warn(_ code: String, _ message: String) {
        warnings.append(TaskWarning(code, message))
    }

    /// Every early stop is a warning, never silent.
    mutating func stop(_ reason: String) {
        stopReason = reason
        warn("workerStopped", "Stopped gathering information early: \(reason)")
    }

    /// Replaces a raw output with the facts an extractor kept from it.
    mutating func condensed(at index: Int, facts: [Finding], text: String) {
        observations[index].facts = facts
        observations[index].text = text
    }

    /// Keeps the scratchpad within budget by shortening the oldest observations first (spec §13 compaction).
    mutating func compact(to budget: Int) {
        var total = usedBytes
        var index = 0
        while total > budget, index < observations.count - 1 {
            let before = observations[index].text.utf8.count
            observations[index].text = observations[index].text.clipped(to: 300)
            total -= before - observations[index].text.utf8.count
            index += 1
        }
    }

    /// Once subtasks are planned, the detailed observations are represented by their compact facts.
    mutating func abbreviateRawOutputs() {
        for index in observations.indices where observations[index].call != nil && !observations[index].failed {
            observations[index].text = observations[index].text.clipped(to: 300)
        }
    }

    /// Scratchpad for the next decision: each call with its observation, and the round's thought.
    var promptEntries: [Prompts.Entry] {
        observations.map { observation in
            let label = observation.thought.map { "Thought: \($0)\nAction: \(observation.name)" } ?? observation.name
            return Prompts.Entry(label: label, data: observation.text)
        }
    }

    // MARK: Report

    /// Builds the worker's report deterministically: condensed facts as they are, small raw outputs as one clipped
    /// finding, changes, commands and problems as their own records. Distilled facts (extractors, sub-workers) rank
    /// before raw clipped outputs, so a bounded rendering keeps what was actually found rather than the listing.
    func report(conclusion: String?, keepGrounding: Bool, listingRequest: String? = nil) -> WorkReport {
        var distilled: [Finding] = []
        var findings: [Finding] = []
        var grounding: [Finding] = []
        var changes: [String] = []
        var commands: [String] = []
        var problems: [String] = []
        for observation in observations {
            changes += observation.changes
            problems += observation.problems
            if observation.failed {
                problems.append("\(observation.name): \(observation.text.replacingOccurrences(of: "Not available: ", with: ""))")
                continue
            }
            guard let call = observation.call else {
                distilled += observation.facts ?? []
                continue
            }
            if call.tool.changesFiles {
                changes.append(observation.text.singleLine)
                continue
            }
            if call.tool == .runCommand {
                // "$ program args   (in folder, exit status N)": the command and how it ended, not a file change.
                let header = observation.text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? call.command.joined(separator: " ")
                commands.append(header.hasPrefix("$ ") ? String(header.dropFirst(2)) : header)
            }
            if let facts = observation.facts, !facts.isEmpty {
                // Facts from reading content outrank facts condensed from search hits and listings.
                switch call.tool {
                case .readFile, .runCommand: distilled = facts + distilled
                default: distilled += facts
                }
            } else {
                // Raw outputs below the condense threshold are kept whole: clipping shorter than that threshold
                // silently dropped the end of medium-sized files.
                let limit = observation.isStructured ? 4_000 : Self.condenseThreshold
                let finding = Finding("\(observation.name) → \(observation.text.clipped(to: limit))", source: observation.source)
                if observation.grounding { grounding.append(finding) } else { findings.append(finding) }
            }
        }
        findings = distilled + findings
        // The orientation listing alone cannot answer a task whose worker stopped before its first step.
        if keepGrounding || (stopReason == nil && findings.isEmpty && changes.isEmpty && commands.isEmpty) {
            findings += grounding
        }
        if let stopReason { problems.append(stopReason) }
        let blocked = observations.contains { $0.blocked }
        let empty = findings.isEmpty && changes.isEmpty && commands.isEmpty && (conclusion ?? "").isEmpty
        let status: WorkReport.Status = blocked ? .partial : (empty ? .failed : .done)
        var report = WorkReport(status: status, conclusion: conclusion, findings: findings, changes: changes, commands: commands, problems: problems)
        // Only present a completed, unfiltered listing verbatim. The wording affects presentation
        // after the tool has run, never the thinker's decision or which calls are executed.
        if let listingRequest, status == .done {
            report.directoryListing = currentDirectoryListing(for: listingRequest)
        }
        return report
    }

    private func currentDirectoryListing(for message: String) -> String? {
        guard let listing = observations.last, listing.source == ".", listing.facts == nil,
              observations.allSatisfy({ !$0.failed && $0.call?.tool == .listDirectory && $0.call?.path == "." })
        else { return nil }
        // A stop after a successful explicit lookup (e.g. the model repeated it) does not undo the result.
        // If the worker stopped after orientation alone it has no answer.
        guard !listing.grounding || stopReason == nil else { return nil }
        let plainListing = #"^(?:please\s+)?(?:list|show)(?:\s+me)?\s+(?:the\s+)?(?:files|entries|contents)\s+(?:(?:in|of)\s+(?:this|the current)\s+(?:folder|directory)|here)[.!?]?$"#
        guard message.trimmed.range(of: plainListing, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return listing.text
    }

    /// What is known so far, as record lines for a planning or writing prompt.
    /// The findings alone (no status, change or problem records), as material for writing a file.
    func facts(limit: Int) -> [String] {
        var used = 0
        var lines: [String] = []
        for finding in report(conclusion: nil, keepGrounding: true).findings {
            let line = finding.text.singleLine
            if used + line.utf8.count > limit { break }
            lines.append(line)
            used += line.utf8.count
        }
        return lines
    }

    func knownFacts(limit: Int) -> [String] {
        report(conclusion: nil, keepGrounding: true).rendered(limit: limit).split(separator: "\n").map(String.init)
    }
}
