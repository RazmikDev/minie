import Foundation
import MinieCore

/// Renders runtime events. Answer content goes to stdout; progress and diagnostics to stderr (spec §6.1).
/// Machine formats never contain escapes: JSONL is one event per line, JSON one final object.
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
            writeAnswer(String(decoding: data, as: UTF8.self) + "\n")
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
            writeAnswer(text)
        case .progress(let message, let kind):
            guard standardError.isTerminal else { return }
            standardError.write(ThinkingLog.lines(message, kind: kind) + "\n")
            activityShown = true
        case .warning(let warning):
            beginAnswer()
            standardError.write(Style.yellow("warning: \(warning.message)") + "\n")
        case .toolOutput(_, let stream, let text):
            beginAnswer()
            switch stream {
            case .stdout:
                streamedAnswer = true
                writeAnswer(text)
            case .stderr:
                standardError.write(text)
            }
        case .permissionResolved(_, let decision):
            standardError.write(decision == .deny ? Style.dim("  ✗ denied") + "\n" : Style.green("  ✓ approved") + "\n")
        default:
            break
        }
    }

    /// Closed output pipe cancels the session and suppresses further writes (spec §10.2).
    private func writeAnswer(_ text: String) {
        if !standardOutput.write(text) { onOutputClosed() }
    }

    /// Closes the thinking log before the first line of the answer: one blank line separates the two.
    private func beginAnswer() {
        guard activityShown else { return }
        standardError.write(Style.dim("│") + "\n")
        activityShown = false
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
            if !streamedAnswer, let output = result.output, !ResultRendering.isProcessSummary(output) {
                standardOutput.write(ResultRendering.render(output))
                standardOutput.write("\n")
            } else if streamedAnswer, result.output?.text != nil || ResultRendering.reply(result.output) != nil {
                standardOutput.write("\n")
            }
            ResultRendering.footer(result)
        }
    }
}
