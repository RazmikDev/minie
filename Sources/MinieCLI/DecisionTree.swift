import Darwin
import Foundation
import MinieCore

/// Append-only so a turn survives scrollback and never redraws over an approval.
/// Branches describe the program's choices. Nothing here asks a model for prose.
struct DecisionTree: Sendable {
    let model: String
    let online: Bool
    let readOnly: Bool

    private func rail(_ depth: Int) -> String {
        Style.dim(String(repeating: "│  ", count: depth))
    }

    /// Keep terminal controls out of model tags, file names and tool descriptions.
    /// Continuations stay on the same branch, even for an unbroken path.
    static func wrap(_ text: String, columns: Int) -> [String] {
        let clean = text.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) ? " " : String(scalar)
        }.joined()
        let limit = max(1, columns)
        var lines = [String]()
        var line = ""
        var used = 0
        for word in clean.split(whereSeparator: \.isWhitespace) {
            func cells(_ char: Character) -> Int {
                char.unicodeScalars.map { max(1, Int(wcwidth(wchar_t($0.value)))) }.max() ?? 1
            }
            if !line.isEmpty {
                if used + 1 + word.reduce(0, { $0 + cells($1) }) > limit {
                    lines.append(line)
                    line = ""
                    used = 0
                } else {
                    line += " "
                    used += 1
                }
            }
            for char in word {
                let width = cells(char)
                if used + width > limit && !line.isEmpty {
                    lines.append(line)
                    line = ""
                    used = 0
                }
                line.append(char)
                used += width
            }
        }
        if !line.isEmpty || lines.isEmpty { lines.append(line) }
        return lines
    }

    func header(columns: Int = Terminal.columns()) -> String {
        let title = "\n" + Style.cyan("╭─") + Style.badge("MINIE") + Style.bold("  Decision tree")
        let policy = (online ? "online" : "offline") + (readOnly ? "  ·  read-only" : "")
        let available = columns - "╭─ MINIE   Decision tree   /     ·  ".count - policy.count
        let name = Self.wrap(model, columns: available)
        if available > 0, name.count == 1 {
            return title + Style.dim("   /   ") + Style.blue(name[0]) + Style.dim("  ·  \(policy)") + "\n" + rail(1)
        }
        let details = Self.wrap(model + " · " + policy, columns: columns - 3)
        return title + details.map { "\n" + rail(1) + Style.blue($0) }.joined() + "\n" + rail(1)
    }

    func actor(_ name: String, depth: Int) -> String {
        rail(depth - 1) + Style.cyan("├─● ") + Style.bold(name)
    }

    func end(_ name: String, state: String, depth: Int) -> String {
        let status = state == "completed" ? Style.dim("done") : Style.yellow(state)
        return rail(depth) + Style.dim("╰─ \(name)  ") + status
    }

    func branch(_ choices: [String], selected: String, reason: String, depth: Int, columns: Int = Terminal.columns()) -> String {
        var lines = [rail(depth) + Style.magenta("├─◇ ") + Style.bold("Route")]
        for (index, label) in choices.enumerated() {
            let edge = index == choices.count - 1 ? "╰─" : "├─"
            if label == selected {
                let selected = rail(depth + 1) + Style.magenta(edge + "▶ ") + Style.selection(label)
                let indent = label.count + 10
                let available = columns - 3 * (depth + 1) - indent
                if available < 16 {
                    lines.append(selected)
                    for line in Self.wrap(reason, columns: columns - 3 * depth - 8) {
                        lines.append(rail(depth + 1) + "    " + line)
                    }
                } else {
                    let wrapped = Self.wrap(reason, columns: available)
                    lines.append(selected + Style.dim(" · ") + wrapped[0])
                    for line in wrapped.dropFirst() {
                        let guide = index == choices.count - 1 ? " " : Style.dim("│")
                        lines.append(rail(depth + 1) + guide + String(repeating: " ", count: indent - 2) + line)
                    }
                }
            } else {
                lines.append(rail(depth + 1) + Style.dim(edge + "   " + label))
            }
        }
        return lines.joined(separator: "\n")
    }

    func step(_ message: String, kind: StepKind = .note, depth: Int, mark: String? = nil) -> String {
        let symbol = mark ?? ThinkingLog.mark(kind)
        let prefix = rail(depth)
        let wrapped = Self.wrap(message, columns: Terminal.columns() - 3 * depth - 5)
        return wrapped.enumerated().map { index, text in
            let edge = index == 0 ? Style.dim("├─") + symbol + " " : Style.dim("│   ")
            return prefix + edge + (kind == .note ? Style.dim(text) : text)
        }.joined(separator: "\n")
    }

    func generation(_ purpose: String, queued: Double, seconds: Double, failure: String?, depth: Int) -> String {
        let label = switch purpose {
        case "think.file": "Classify file intent"
        case "think.decide": "Choose a route"
        case "think.calls": "Prepare lookups"
        case "tools.select": "Select tools"
        case "chat.reply", "chat.plain", "respond": "Compose answer"
        case "worker.plan": "Plan subtasks"
        case "worker.step": "Choose next step"
        case "worker.content": "Draft file content"
        case "worker.extract": "Extract evidence"
        default: purpose
        }
        var detail = "\(label)  ·  \(ThinkingLog.duration(seconds))"
        if queued >= 0.05 { detail += "  ·  queued \(ThinkingLog.duration(queued))" }
        if failure != nil { detail += "  ·  failed" }
        return step(detail, kind: .actor, depth: depth, mark: ThinkingLog.generationMark(failed: failure != nil))
    }

    var answer: String { Style.cyan("├─◆ ") + Style.bold("Answer") }

    func footer(_ result: SessionResult, columns: Int = Terminal.columns()) -> String {
        let usage = result.usage
        let label = result.status == .completed ? "✓ completed" : result.status.rawValue
        let status = result.status == .completed ? Style.green(label) : Style.yellow(label)
        let calls = "\(usage.generations) model call\(usage.generations == 1 ? "" : "s")"
        let tools = "\(usage.toolCalls) tool call\(usage.toolCalls == 1 ? "" : "s")"
        let stats = "  ·  \(calls)  ·  \(tools)  ·  "
        let duration = ThinkingLog.duration(usage.elapsed.seconds)
        if 2 + label.count + stats.count + duration.count > columns {
            let rows = Self.wrap(calls + " · " + tools, columns: columns - 3)
            return rows.map { rail(1) + Style.dim($0) + "\n" }.joined() +
                Style.cyan("╰─") + status + Style.dim("  ·  ") + Style.bold(duration) + "\n"
        }
        return Style.cyan("╰─") + status + Style.dim(stats) + Style.bold(duration) + "\n"
    }
}
