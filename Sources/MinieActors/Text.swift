import Foundation
import MinieCore

/// Conservative token estimate used for planning before a request is built; real limits are enforced by the model.
enum TokenEstimate {
    static func tokens(_ text: String) -> Int { max(1, text.utf8.count / 3) }
    static func bytes(forTokens tokens: Int) -> Int { tokens * 3 }
}

extension String {
    /// Collapses whitespace so a value fits on one record line.
    var singleLine: String {
        split(whereSeparator: { $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ⏎ ")
    }

    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The first `limit` bytes, cut back to a character boundary.
    func prefixBytes(_ limit: Int) -> String {
        guard utf8.count > limit else { return self }
        var end = max(0, limit)
        while end > 0 {
            if let prefix = String(utf8.prefix(end)) { return prefix }
            end -= 1
        }
        return ""
    }

    /// At most `limit` bytes; a cut text ends in a marker so the model knows the rest is missing.
    func clipped(to limit: Int) -> String {
        guard utf8.count > limit else { return self }
        return prefixBytes(max(0, limit - 20)) + "\n[truncated]"
    }

    /// Removes a code fence a model wraps file content in despite instructions.
    var strippingCodeFence: String {
        var lines = split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        if lines.count >= 2, lines[0].hasPrefix("```"), lines[lines.count - 1].trimmingCharacters(in: .whitespaces) == "```" {
            lines = Array(lines[1 ..< lines.count - 1])
        }
        let content = lines.joined(separator: "\n")
        return content.isEmpty ? "" : content + "\n"
    }
}

extension ModelRequest {
    /// The estimate prompts are fitted with.
    var tokens: Int { TokenEstimate.tokens(instructions) + TokenEstimate.tokens(prompt) }
}
