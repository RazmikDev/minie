import Foundation
import MinieCore

// Internal messages between the roots (chat agent, headless respond), the thinker, the worker and extraction
// subagents.
//
// Typed on the wire (Codable task input/output) and rendered into prompts as one-line records so each costs a
// few tokens:
//   G <goal>                 W <context the worker needs>
//   F <fact> @<source>       C <change made>        R <command run>    P <problem>
//   S <status>               A <the worker's conclusion>

/// Root → thinker: the message (the session request) with whatever conversation the root keeps. Headless roots
/// send it empty.
public struct ThinkRequest: Codable, Sendable, Hashable {
    /// Recent turns, oldest first, already trimmed to the root's context budget.
    public var history: [ChatTurn]
    /// Compact results of earlier work, oldest first.
    public var memory: [String]
    /// Act even when the wording does not look like it needs tools (`--agent`).
    public var forceAct: Bool

    public init(history: [ChatTurn] = [], memory: [String] = [], forceAct: Bool = false) {
        self.history = history
        self.memory = memory
        self.forceAct = forceAct
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        history = try container.decodeIfPresent([ChatTurn].self, forKey: .history) ?? []
        memory = try container.decodeIfPresent([String].self, forKey: .memory) ?? []
        forceAct = try container.decodeIfPresent(Bool.self, forKey: .forceAct) ?? false
    }
}

/// Thinker → root: how to handle the message, and the worker's task when tools are needed.
public struct Decision: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        /// Answer from knowledge, the conversation and environment facts; nothing is looked up or changed.
        case respond
        /// A few read-only tool calls the thinker already chose (`work.calls`), then answer from their results.
        case quick
        /// Hand `work` to the worker for reasoning rounds, changes and commands; answer from its report.
        case delegate
    }

    public var kind: Kind
    public var work: WorkRequest?
    /// Why, in a few words (for progress and diagnostics), e.g. "path named", "model: needs files".
    public var reason: String

    public init(kind: Kind, work: WorkRequest? = nil, reason: String) {
        self.kind = kind
        self.work = work
        self.reason = reason
    }

    public static func respond(_ reason: String) -> Decision { Decision(kind: .respond, reason: reason) }
    public static func quick(_ work: WorkRequest, reason: String) -> Decision { Decision(kind: .quick, work: work, reason: reason) }
    public static func delegate(_ work: WorkRequest, reason: String) -> Decision { Decision(kind: .delegate, work: work, reason: reason) }
}

/// One read-only tool call chosen by the thinker for the quick path.
public struct ToolCall: Codable, Sendable, Hashable {
    public var tool: String
    /// File or folder path; `.` is the current folder.
    public var path: String
    public var query: String

    public init(tool: String, path: String = ".", query: String = "") {
        self.tool = tool
        self.path = path
        self.query = query
    }
}

/// Thinker or chat agent → worker: a self-contained task. The worker never sees the conversation.
public struct WorkRequest: Codable, Sendable, Hashable {
    public var goal: String
    /// Facts from the conversation the worker needs (short lines).
    public var context: [String]
    /// The user asked for changes (create, move, edit, run).
    public var mayChange: Bool
    /// Routed only because the request names identifiers: report `notApplicable` if this folder does not define them.
    public var requireMatches: Bool
    /// `deep`: grounding and reason–act rounds. `quick`: run `calls` once and report, no reasoning.
    public var mode: Mode
    /// The read-only calls of a quick lookup, chosen by the thinker.
    public var calls: [ToolCall]

    public enum Mode: String, Codable, Sendable {
        case deep, quick
    }

    public init(goal: String, context: [String] = [], mayChange: Bool = false, requireMatches: Bool = false, mode: Mode = .deep, calls: [ToolCall] = []) {
        self.goal = goal
        self.context = context
        self.mayChange = mayChange
        self.requireMatches = requireMatches
        self.mode = mode
        self.calls = calls
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        goal = try container.decode(String.self, forKey: .goal)
        context = try container.decodeIfPresent([String].self, forKey: .context) ?? []
        mayChange = try container.decodeIfPresent(Bool.self, forKey: .mayChange) ?? false
        requireMatches = try container.decodeIfPresent(Bool.self, forKey: .requireMatches) ?? false
        mode = try container.decodeIfPresent(Mode.self, forKey: .mode) ?? .deep
        calls = try container.decodeIfPresent([ToolCall].self, forKey: .calls) ?? []
    }

    public var rendered: String {
        (["G \(goal)"] + context.map { "W \($0)" }).joined(separator: "\n")
    }
}

/// One fact with where it came from.
public struct Finding: Codable, Sendable, Hashable {
    public var text: String
    public var source: String?

    public init(_ text: String, source: String? = nil) {
        self.text = text
        self.source = source
    }

    public var rendered: String {
        "F \(text.singleLine)" + (source.map { " @\($0)" } ?? "")
    }
}

/// Worker → chat agent: what was found, changed and what failed. Never raw tool output.
public struct WorkReport: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable {
        case done, partial, notApplicable, failed
    }

    public var status: Status
    /// The worker's own one-sentence answer, written when it decided enough was known.
    public var conclusion: String?
    public var findings: [Finding]
    public var changes: [String]
    /// Commands that were run (with their exit status). Running a command is not a file change.
    public var commands: [String]
    public var problems: [String]

    public init(status: Status, conclusion: String? = nil, findings: [Finding] = [], changes: [String] = [], commands: [String] = [], problems: [String] = []) {
        self.status = status
        self.conclusion = conclusion
        self.findings = findings
        self.changes = changes
        self.commands = commands
        self.problems = problems
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = try container.decode(Status.self, forKey: .status)
        conclusion = try container.decodeIfPresent(String.self, forKey: .conclusion)
        findings = try container.decodeIfPresent([Finding].self, forKey: .findings) ?? []
        changes = try container.decodeIfPresent([String].self, forKey: .changes) ?? []
        commands = try container.decodeIfPresent([String].self, forKey: .commands) ?? []
        problems = try container.decodeIfPresent([String].self, forKey: .problems) ?? []
    }

    /// Labeled rendering for the chat agent's reply prompt (the human boundary): the small model misreads
    /// single-letter records there. Empty sections are omitted; changes and problems survive trimming.
    public func forReply(limit: Int) -> String {
        var lines = ["Status: \(status == .done ? "done" : status == .partial ? "partly done" : "failed")"]
        if let conclusion, !conclusion.isEmpty { lines.append("Conclusion: \(conclusion.singleLine)") }
        if !changes.isEmpty { lines.append("Changed on the Mac:"); lines += changes.map { "- \($0.singleLine)" } }
        if !commands.isEmpty { lines.append("Ran:"); lines += commands.map { "- \($0.singleLine)" } }
        if !problems.isEmpty { lines.append("Problems:"); lines += problems.map { "- \($0.singleLine)" } }
        var used = lines.reduce(0) { $0 + $1.utf8.count + 1 }
        var found: [String] = []
        for finding in findings {
            let line = "- \(finding.text.singleLine)" + (finding.source.map { " (\($0))" } ?? "")
            if used + line.utf8.count + 1 > limit { break }
            found.append(line)
            used += line.utf8.count + 1
        }
        if !found.isEmpty { lines.append("Found:"); lines += found }
        if changes.isEmpty { lines.append("Nothing was changed.") }
        return lines.joined(separator: "\n")
    }

    /// Plain text for a user who has no chat agent in front of the worker (headless `minie "request"`): the
    /// conclusion first, then what changed, ran or failed, then the findings that fit `limit`.
    public func forDisplay(limit: Int) -> String {
        var lines: [String] = []
        if let conclusion, !conclusion.isEmpty { lines.append(conclusion.singleLine) }
        if !changes.isEmpty { lines.append("Changed:"); lines += changes.map { "- \($0.singleLine)" } }
        if !commands.isEmpty { lines.append("Ran:"); lines += commands.map { "- \($0.singleLine)" } }
        if !problems.isEmpty { lines.append("Problems:"); lines += problems.map { "- \($0.singleLine)" } }
        var used = lines.reduce(0) { $0 + $1.utf8.count + 1 }
        var found: [String] = []
        for finding in findings {
            let line = "- \(finding.text.singleLine)" + (finding.source.map { " (\($0))" } ?? "")
            if used + line.utf8.count + 1 > limit { break }
            found.append(line)
            used += line.utf8.count + 1
        }
        if !found.isEmpty { lines.append(found.count < findings.count ? "Found (first \(found.count) of \(findings.count)):" : "Found:"); lines += found }
        switch status {
        case .done, .notApplicable: break
        case .partial: lines.append("Partly done.")
        case .failed where lines.isEmpty: lines.append("Nothing was found.")
        case .failed: break
        }
        return lines.joined(separator: "\n")
    }

    /// Record lines within `limit` bytes; changes and problems are kept before findings are trimmed.
    public func rendered(limit: Int) -> String {
        var lines = ["S \(status.rawValue)"]
        if let conclusion, !conclusion.isEmpty { lines.append("A \(conclusion.singleLine)") }
        lines += changes.map { "C \($0.singleLine)" }
        lines += commands.map { "R \($0.singleLine)" }
        lines += problems.map { "P \($0.singleLine)" }
        var used = lines.reduce(0) { $0 + $1.utf8.count + 1 }
        var omitted = 0
        for finding in findings {
            let line = finding.rendered
            if used + line.utf8.count + 1 > limit { omitted += 1; continue }
            lines.append(line)
            used += line.utf8.count + 1
        }
        if omitted > 0 { lines.append("P \(omitted) more finding(s) omitted to fit") }
        return lines.joined(separator: "\n")
    }
}

/// Worker → extraction subagent: one large tool output and what the worker is looking for.
public struct ExtractRequest: Codable, Sendable, Hashable {
    public var goal: String
    /// Which call produced the text, e.g. `read_file(/path/Package.swift)`.
    public var label: String
    /// Default source for facts (path or tool); line numbers are appended when the extractor gives them.
    public var source: String
    public var text: String
}

/// Extraction subagent → worker.
public struct Extract: Codable, Sendable, Hashable {
    public var relevant: Bool
    public var facts: [Finding]

    public static let maxFacts = 8

    static let schema = StructuredSchema.object(name: "Extract", description: "Facts from the text that help the goal.", properties: [
        .init("relevant", .boolean(), description: "Whether the text contains anything that helps the goal."),
        .init("facts", .array(of: .object(name: "Fact", properties: [
            .init("fact", .string(), description: "One short fact, quoting exact names, values and paths."),
            .init("line", .integer(), description: "Line number the fact comes from, if the text shows one.", isOptional: true),
        ]), maxItems: maxFacts), description: "At most 8 facts, most important first. Empty if nothing is relevant."),
    ])

    /// Maps guided output to findings, attaching `source` and `:Lnn` when a line is given.
    static func parse(_ value: JSONValue, source: String) -> Extract {
        let facts = (value["facts"]?.arrayValue ?? []).prefix(maxFacts).compactMap { item -> Finding? in
            guard let text = item["fact"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            let line = item["line"]?.intValue.flatMap { $0 > 0 ? $0 : nil }
            return Finding(text, source: line.map { "\(source):L\($0)" } ?? source)
        }
        return Extract(relevant: value["relevant"]?.boolValue ?? !facts.isEmpty, facts: Array(facts))
    }
}

extension String {
    /// Collapses whitespace so a value fits on one record line.
    var singleLine: String {
        split(whereSeparator: { $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ⏎ ")
    }
}
