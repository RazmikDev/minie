import Foundation
import MinieCore

// Internal messages between the chat agent, the worker and extraction subagents.
//
// Typed on the wire (Codable task input/output) and rendered into prompts as one-line records so each costs a
// few tokens:
//   G <goal>                 W <context the worker needs>
//   F <fact> @<source>       C <change made>        P <problem>        S <status>

/// Chat agent → worker: a self-contained task. The worker never sees the conversation.
public struct WorkRequest: Codable, Sendable, Hashable {
    public var goal: String
    /// Facts from the conversation the worker needs (short lines).
    public var context: [String]
    /// The user asked for changes (create, move, edit, run).
    public var mayChange: Bool
    /// Routed only because the request names identifiers: report `notApplicable` if this folder does not define them.
    public var requireMatches: Bool

    public init(goal: String, context: [String] = [], mayChange: Bool = false, requireMatches: Bool = false) {
        self.goal = goal
        self.context = context
        self.mayChange = mayChange
        self.requireMatches = requireMatches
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
    public var findings: [Finding]
    public var changes: [String]
    public var problems: [String]

    public init(status: Status, findings: [Finding] = [], changes: [String] = [], problems: [String] = []) {
        self.status = status
        self.findings = findings
        self.changes = changes
        self.problems = problems
    }

    /// Labeled rendering for the chat agent's reply prompt (the human boundary): the small model misreads
    /// single-letter records there. Empty sections are omitted; changes and problems survive trimming.
    public func forReply(limit: Int) -> String {
        var lines = ["Status: \(status == .done ? "done" : status == .partial ? "partly done" : "failed")"]
        if !changes.isEmpty { lines.append("Changed on the Mac:"); lines += changes.map { "- \($0.singleLine)" } }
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

    /// Record lines within `limit` bytes; changes and problems are kept before findings are trimmed.
    public func rendered(limit: Int) -> String {
        var lines = ["S \(status.rawValue)"]
        lines += changes.map { "C \($0.singleLine)" }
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
