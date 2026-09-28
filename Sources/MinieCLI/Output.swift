import Darwin
import Foundation
import MinieCore
import Synchronization

/// Writes to a file descriptor, detecting a closed pipe (EPIPE) instead of dying on SIGPIPE.
final class OutputStream: Sendable {
    let descriptor: Int32
    private let closed = Mutex(false)

    init(_ descriptor: Int32) {
        self.descriptor = descriptor
    }

    var isTerminal: Bool { isatty(descriptor) == 1 }
    var isClosed: Bool { closed.withLock { $0 } }

    /// Returns false once the reader has gone away.
    @discardableResult
    func write(_ string: String) -> Bool {
        if isClosed { return false }
        var bytes = Array(string.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeMutableBytes { Darwin.write(descriptor, $0.baseAddress! + offset, $0.count - offset) }
            if written < 0 {
                if errno == EINTR { continue }
                closed.withLock { $0 = true }
                return false
            }
            offset += written
        }
        return true
    }
}

let standardOutput = OutputStream(STDOUT_FILENO)
let standardError = OutputStream(STDERR_FILENO)

enum Style {
    static let enabled = standardError.isTerminal && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
    static func dim(_ text: String) -> String { enabled ? "\u{1B}[2m\(text)\u{1B}[0m" : text }
    static func bold(_ text: String) -> String { enabled ? "\u{1B}[1m\(text)\u{1B}[0m" : text }
    static func yellow(_ text: String) -> String { enabled ? "\u{1B}[33m\(text)\u{1B}[0m" : text }
    static func red(_ text: String) -> String { enabled ? "\u{1B}[31m\(text)\u{1B}[0m" : text }
    static func cyan(_ text: String) -> String { enabled ? "\u{1B}[36m\(text)\u{1B}[0m" : text }
    static func magenta(_ text: String) -> String { enabled ? "\u{1B}[35m\(text)\u{1B}[0m" : text }
    static func italic(_ text: String) -> String { enabled ? "\u{1B}[3m\(text)\u{1B}[23m" : text }
}

/// Renders runtime events. Answer content goes to stdout; progress and diagnostics to stderr (spec §6.1).
actor EventRenderer: EventSink {
    let format: OutputFormat
    let onOutputClosed: @Sendable () -> Void
    private var streamedAnswer = false
    /// Thinking lines (progress) have been printed for this session and the answer has not started yet.
    private var activityShown = false
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    init(format: OutputFormat, onOutputClosed: @escaping @Sendable () -> Void) {
        self.format = format
        self.onOutputClosed = onOutputClosed
    }

    func send(_ event: SessionEvent) async {
        switch format {
        case .jsonl:
            guard let data = try? encoder.encode(event) else { return }
            if !standardOutput.write(String(decoding: data, as: UTF8.self) + "\n") { onOutputClosed() }
        case .json:
            // Only the final result is written, by `finish`.
            break
        case .text, .markdown:
            renderHuman(event)
        }
    }

    private func renderHuman(_ event: SessionEvent) {
        switch event.payload {
        case .outputDelta(let text, _):
            beginAnswer()
            streamedAnswer = true
            if !standardOutput.write(text) { onOutputClosed() }
        case .progress(let message, let kind):
            // The thinking log: what was read, searched and decided, as dim lines hanging off a bar at the left, so
            // the answer that follows at the margin in full intensity is unmistakably the answer. Each kind of
            // step has its own mark: ◦ a thought, ▸ a tool call, ◆ an agent step, · anything else.
            guard standardError.isTerminal else { return }
            standardError.write(Self.thinkingLines(message, kind: kind) + "\n")
            activityShown = true
        case .warning(let warning):
            beginAnswer()
            standardError.write(Style.yellow("warning: \(warning.message)") + "\n")
        case .toolOutput(_, let stream, let text):
            beginAnswer()
            streamedAnswer = streamedAnswer || stream == "stdout"
            if stream == "stdout" {
                if !standardOutput.write(text) { onOutputClosed() }
            } else {
                standardError.write(text)
            }
        case .permissionResolved(_, let decision):
            standardError.write(Style.dim(decision == .deny ? "  ✗ denied\n" : "  ✓ approved\n"))
        default:
            break
        }
    }

    /// Closes the thinking log before the first line of the answer: one blank line separates the two.
    private func beginAnswer() {
        guard activityShown else { return }
        standardError.write(Style.dim("│") + "\n")
        activityShown = false
    }

    static let thinkingBar = "│ "
    static let thinkingContinuation = "│   "

    /// The mark for a kind of step, and how it is colored (the text itself stays dim; thoughts are also italic).
    static func mark(_ kind: StepKind) -> (glyph: String, styled: String) {
        switch kind {
        case .thought: ("◦", Style.dim("◦"))
        case .tool: ("▸", Style.cyan("▸"))
        case .agent: ("◆", Style.magenta("◆"))
        case .note: ("·", Style.dim("·"))
        }
    }

    /// One progress message as bar-prefixed lines wrapped to the terminal width: the first line carries the
    /// kind's mark, continuation lines are indented under the text so a long thought reads as one block rather
    /// than running back to the margin.
    static func thinkingLines(_ message: String, kind: StepKind = .note, width: Int? = nil) -> String {
        let (glyph, styled) = mark(kind)
        let body = plainThinkingLines(message, width: width)
        return body.enumerated().map { index, line in
            let text = kind == .thought ? Style.italic(Style.dim(line)) : Style.dim(line)
            return index == 0 ? Style.dim(thinkingBar) + styled + " " + text : Style.dim(thinkingContinuation) + text
        }.joined(separator: "\n")
    }

    /// Wrapped text lines without bar or mark; the first line leaves room for the mark.
    static func plainThinkingLines(_ message: String, width: Int? = nil) -> [String] {
        let columns = width ?? terminalColumns()
        let firstRoom = max(20, columns - thinkingContinuation.count)
        let room = max(20, columns - thinkingContinuation.count)
        var lines: [String] = []
        for paragraph in message.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var current = ""
            var limit = lines.isEmpty ? firstRoom : room
            for word in paragraph.split(separator: " ") {
                if current.isEmpty {
                    current = String(word)
                } else if current.count + 1 + word.count <= limit {
                    current += " " + word
                } else {
                    lines.append(current)
                    limit = room
                    current = String(word)
                }
            }
            lines.append(current)
        }
        return lines
    }

    static func terminalColumns() -> Int {
        var size = winsize()
        if ioctl(STDERR_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0 { return Int(size.ws_col) }
        if let env = ProcessInfo.processInfo.environment["COLUMNS"], let columns = Int(env), columns > 0 { return columns }
        return 80
    }

    /// Writes the final result: remaining answer text plus a summary on stderr, or one JSON object.
    func finish(_ result: SessionResult) {
        beginAnswer()
        switch format {
        case .json:
            if let data = try? encoder.encode(result) {
                standardOutput.write(String(decoding: data, as: UTF8.self) + "\n")
            }
        case .jsonl:
            break
        case .text, .markdown:
            if !streamedAnswer, let output = result.output, !Self.isProcessSummary(output) {
                standardOutput.write(Self.render(output))
                standardOutput.write("\n")
            } else if streamedAnswer, result.output?.text != nil || Self.chatReply(result.output) != nil {
                standardOutput.write("\n")
            }
            Self.renderFooter(result)
        }
    }

    /// `exec` results are streamed live; their structured summary is only shown in JSON formats.
    static func isProcessSummary(_ value: ResultValue) -> Bool {
        if case .structured(let json) = value { return json["exitStatus"] != nil }
        return false
    }

    /// The chat agent returns `{reply, memory?, report?}`; only the reply is for the user.
    static func chatReply(_ value: ResultValue?) -> String? {
        if case .structured(let json)? = value { return json["reply"]?.stringValue }
        return nil
    }

    static func render(_ value: ResultValue) -> String {
        if let reply = chatReply(value) { return reply }
        switch value {
        case .text(let text):
            return text
        case .structured(let json):
            if let matches = json["matches"]?.arrayValue {
                let lines = matches.map { match in
                    [match["path"]?.stringValue, match["line"]?.intValue.map(String.init), match["text"]?.stringValue]
                        .compactMap { $0 }.joined(separator: ":")
                }
                return lines.isEmpty ? "No matches." : lines.joined(separator: "\n")
            }
            if let summary = json["summary"]?.stringValue {
                return summary
            }
            if let entries = json["entries"]?.arrayValue {
                return entries.map { entry in
                    let name = entry["name"]?.stringValue ?? "?"
                    return entry["kind"]?.stringValue == "directory" ? name + "/" : name
                }.joined(separator: "\n")
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return (try? String(decoding: encoder.encode(json), as: UTF8.self)) ?? "\(json)"
        }
    }

    static func renderFooter(_ result: SessionResult) {
        for warning in result.warnings {
            standardError.write(Style.yellow("warning: \(warning.message)") + "\n")
        }
        for failure in result.failures {
            standardError.write(Style.red("error [\(failure.code.rawValue)]: \(failure.message)") + "\n")
        }
        for effect in result.effects where effect.outcome != .notApplied {
            let mark = effect.outcome == .applied ? "changed" : "effects not tracked"
            standardError.write(Style.dim("\(mark): \(effect.summary)") + "\n")
        }
        let fileSources = result.sources.filter { $0.kind == .file }
        if !fileSources.isEmpty {
            let list = fileSources.map { source in
                "\((source.identity as NSString).lastPathComponent)\(source.locator.map { ":\($0)" } ?? "")"
            }
            standardError.write(Style.dim("sources: \(list.joined(separator: ", "))") + "\n")
        }
        if result.status == .cancelled {
            standardError.write(Style.dim("cancelled") + "\n")
        } else if result.usage.generations > 0, standardError.isTerminal {
            let seconds = String(format: "%.1f", result.usage.elapsed.seconds)
            standardError.write(Style.dim("\(result.status.rawValue) · on-device · \(result.usage.generations) generation(s) · \(seconds)s") + "\n")
        }
    }
}
