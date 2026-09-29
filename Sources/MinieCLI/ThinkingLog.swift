import Foundation
import MinieCore

/// The thinking log: what was read, searched and decided, as dim lines hanging off a bar at the left, so the
/// answer that follows at the margin in full intensity is unmistakably the answer. Each kind of step has its own
/// mark: ◦ a thought, ▸ a tool call, ◆ an actor's step, ◇ a decision (where control goes next), ● a model
/// generation, · anything else; ↳ and ↲ mark an actor starting a child and the child returning. Steps of a child
/// actor (the thinker, a worker, an extractor) are indented under the actor that started it, so the log reads as the
/// stack of who did what.
enum ThinkingLog {
    static let bar = "│ "
    static let continuation = "│   "
    /// Indentation per level of the actor tree.
    static let level = "  "

    /// The colored mark for a kind of step (the text itself stays dim; thoughts are also italic).
    static func mark(_ kind: StepKind) -> String {
        switch kind {
        case .thought: Style.dim("◦")
        case .tool: Style.cyan("▸")
        case .actor: Style.magenta("◆")
        case .decision: Style.bold(Style.magenta("◇"))
        case .note: Style.dim("·")
        }
    }

    /// The mark of an actor handing control to a child.
    static let handOff = Style.magenta("↳")

    /// The mark of a child handing control back: dim when it completed, yellow otherwise.
    static func handBack(completed: Bool) -> String {
        completed ? Style.dim("↲") : Style.yellow("↲")
    }

    /// The mark of a model generation: blue, a failed one red.
    static func generationMark(failed: Bool) -> String {
        failed ? Style.red("●") : Style.blue("●")
    }

    /// One progress message as bar-prefixed lines wrapped to the terminal width: the first line carries the
    /// kind's mark, continuation lines are indented under the text so a long thought reads as one block rather
    /// than running back to the margin. `depth` indents the whole block under its parent actor.
    static func lines(_ message: String, kind: StepKind = .note, depth: Int = 0, mark: String? = nil, width: Int? = nil) -> String {
        let mark = mark ?? self.mark(kind)
        let indent = String(repeating: level, count: max(0, depth))
        return plainLines(message, width: width.map { $0 - indent.count } ?? (Terminal.columns() - indent.count)).enumerated().map { index, line in
            let text = kind == .thought ? Style.italic(Style.dim(line)) : Style.dim(line)
            return index == 0 ? Style.dim(bar) + indent + mark + " " + text : Style.dim(continuation) + indent + text
        }.joined(separator: "\n")
    }

    /// A model generation as one log line: which actor asked, for what, how long it waited for the model (which
    /// serves one generation at a time) and how long it took.
    static func generation(actor: String, purpose: String, queued: Double, seconds: Double, failure: String?) -> String {
        var line = "\(actor) ⇢ model · \(purpose) · \(duration(seconds))"
        if queued >= 0.05 { line += " · waited \(duration(queued))" }
        if let failure { line += " · failed: \(failure)" }
        return line
    }

    /// "0.4 s", "12.3 s", "1 m 05 s".
    static func duration(_ seconds: Double) -> String {
        guard seconds >= 60 else { return String(format: "%.1f s", seconds) }
        let whole = Int(seconds.rounded())
        return String(format: "%d m %02d s", whole / 60, whole % 60)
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
