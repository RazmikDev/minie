import Foundation
import MinieCore

/// The thinking log: what was read, searched and decided, as dim lines hanging off a bar at the left, so the
/// answer that follows at the margin in full intensity is unmistakably the answer. Each kind of step has its own
/// mark: ◦ a thought, ▸ a tool call, ◆ an agent step, · anything else.
enum ThinkingLog {
    static let bar = "│ "
    static let continuation = "│   "

    /// The colored mark for a kind of step (the text itself stays dim; thoughts are also italic).
    static func mark(_ kind: StepKind) -> String {
        switch kind {
        case .thought: Style.dim("◦")
        case .tool: Style.cyan("▸")
        case .agent: Style.magenta("◆")
        case .note: Style.dim("·")
        }
    }

    /// One progress message as bar-prefixed lines wrapped to the terminal width: the first line carries the
    /// kind's mark, continuation lines are indented under the text so a long thought reads as one block rather
    /// than running back to the margin.
    static func lines(_ message: String, kind: StepKind = .note, width: Int? = nil) -> String {
        let mark = mark(kind)
        return plainLines(message, width: width).enumerated().map { index, line in
            let text = kind == .thought ? Style.italic(Style.dim(line)) : Style.dim(line)
            return index == 0 ? Style.dim(bar) + mark + " " + text : Style.dim(continuation) + text
        }.joined(separator: "\n")
    }

    /// Wrapped text lines without bar or mark; every line leaves room for the bar and the mark.
    static func plainLines(_ message: String, width: Int? = nil) -> [String] {
        let room = max(20, (width ?? Terminal.columns()) - continuation.count)
        var lines: [String] = []
        for paragraph in message.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var current = ""
            for word in paragraph.split(separator: " ") {
                if current.isEmpty {
                    current = String(word)
                } else if current.count + 1 + word.count <= room {
                    current += " " + word
                } else {
                    lines.append(current)
                    current = String(word)
                }
            }
            lines.append(current)
        }
        return lines
    }
}
