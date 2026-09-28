import Foundation

// The three renderings of a worker report. Changes, commands and problems always survive; findings fill the
// remaining bytes in order, so a bounded rendering keeps what was actually found.

extension WorkReport {
    /// Record lines for the next agent: the compact form the worker's own prompts and memory-rendering read.
    func rendered(limit: Int) -> String {
        var lines = ["S \(status.rawValue)"]
        if let conclusion, !conclusion.isEmpty { lines.append("A \(conclusion.singleLine)") }
        lines += changes.map { "C \($0.singleLine)" }
        lines += commands.map { "R \($0.singleLine)" }
        lines += problems.map { "P \($0.singleLine)" }
        let (kept, omitted) = fitting(findings.map(\.rendered), after: lines, limit: limit)
        lines += kept
        if omitted > 0 { lines.append("P \(omitted) more finding(s) omitted to fit") }
        return lines.joined(separator: "\n")
    }

    /// Labeled rendering for the chat agent's reply prompt (the human boundary): the small model misreads
    /// single-letter records there. Empty sections are omitted; the reply is told explicitly when nothing changed.
    func forReply(limit: Int) -> String {
        var lines = ["Status: \(status == .done ? "done" : status == .partial ? "partly done" : "failed")"]
        if let conclusion, !conclusion.isEmpty { lines.append("Conclusion: \(conclusion.singleLine)") }
        lines += Self.section("Changed on the Mac:", changes.map(Self.bullet))
        lines += Self.section("Ran:", commands.map(Self.bullet))
        lines += Self.section("Problems:", problems.map(Self.bullet))
        let (found, _) = fitting(findings.map(Self.bullet), after: lines, limit: limit)
        lines += Self.section("Found:", found)
        if changes.isEmpty { lines.append("Nothing was changed.") }
        return lines.joined(separator: "\n")
    }

    /// Plain text for a user with no chat agent in front of the worker (headless `minie "request"`): the
    /// conclusion first, then what changed, ran or failed, then the findings that fit.
    func forDisplay(limit: Int) -> String {
        var lines: [String] = []
        if let conclusion, !conclusion.isEmpty { lines.append(conclusion.singleLine) }
        lines += Self.section("Changed:", changes.map(Self.bullet))
        lines += Self.section("Ran:", commands.map(Self.bullet))
        lines += Self.section("Problems:", problems.map(Self.bullet))
        let (found, omitted) = fitting(findings.map(Self.bullet), after: lines, limit: limit)
        lines += Self.section(omitted > 0 ? "Found (first \(found.count) of \(findings.count)):" : "Found:", found)
        switch status {
        case .done, .notApplicable: break
        case .partial: lines.append("Partly done.")
        case .failed where lines.isEmpty: lines.append("Nothing was found.")
        case .failed: break
        }
        return lines.joined(separator: "\n")
    }

    private static func bullet(_ text: String) -> String {
        "- \(text.singleLine)"
    }

    private static func bullet(_ finding: Finding) -> String {
        bullet(finding.text) + (finding.source.map { " (\($0))" } ?? "")
    }

    /// A heading over its bullets, or nothing when there are none.
    private static func section(_ heading: String, _ bullets: [String]) -> [String] {
        bullets.isEmpty ? [] : [heading] + bullets
    }

    /// The leading `candidates` that fit `limit` bytes once `fixed` lines are counted, and how many were left out.
    /// Findings are ranked most important first, so the kept set is always a prefix.
    private func fitting(_ candidates: [String], after fixed: [String], limit: Int) -> (kept: [String], omitted: Int) {
        var used = fixed.reduce(0) { $0 + $1.utf8.count + 1 }
        var kept: [String] = []
        for line in candidates {
            if used + line.utf8.count + 1 > limit { break }
            kept.append(line)
            used += line.utf8.count + 1
        }
        return (kept, candidates.count - kept.count)
    }
}
