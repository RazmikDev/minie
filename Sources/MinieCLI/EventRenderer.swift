import Foundation
import MinieCore
import MinieWorkflows

/// Renders runtime events. Answer content goes to stdout; progress and diagnostics to stderr (spec §6.1).
/// Machine formats never contain escapes: JSONL is one event per line, JSON one final object.
actor EventRenderer: EventSink {
    let format: OutputFormat
    let onOutputClosed: @Sendable () -> Void
    private var streamedAnswer = false
    /// Thinking lines (progress) have been printed for this session and the answer has not started yet.
    private var activityShown = false
    /// The session's tasks as actors of the log, so every line is indented under the actor that produced it.
    private var actors: [TaskID: Actor] = [:]
    /// How many actors of one name a parent has started, to number parallel subagents ("Subagent 2").
    private var siblings: [String: Int] = [:]
    /// Log lines that arrived while the answer was streaming (the reply's own generation): shown after it.
    private var afterAnswer: [String] = []
    private var answerStreaming = false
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
            answerStreaming = true
            writeAnswer(text)
        case .progress(let message, let kind):
            let actor = event.taskID.flatMap { actors[$0] }
            log(Self.attributed(message, kind: kind, to: actor?.name), kind: kind, depth: actor?.depth ?? 0)
        case .taskStateChanged(let title, let kind, let parentID, let state, let attempt):
            trace(event, title: title, kind: kind, parentID: parentID, state: state, attempt: attempt)
        case .generation(let purpose, let queued, let seconds, let failure):
            let actor = event.taskID.flatMap { actors[$0] }
            if let id = event.taskID {
                actors[id]?.generations += 1
                actors[id]?.modelSeconds += seconds
            }
            log(ThinkingLog.generation(actor: actor?.name ?? "Minie", purpose: purpose, queued: queued, seconds: seconds, failure: failure),
                depth: actor?.depth ?? 0, mark: ThinkingLog.generationMark(failed: failure != nil))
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

    // MARK: The actor trace

    /// A task of the session as the log shows it.
    private struct Actor {
        var name: String
        var depth: Int
        var started: Date?
        var generations = 0
        var modelSeconds = 0.0
    }

    /// One thinking-log line (terminal only). While the answer streams, lines wait until it has ended.
    private func log(_ message: String, kind: StepKind = .note, depth: Int, mark: String? = nil) {
        guard standardError.isTerminal else { return }
        let lines = ThinkingLog.lines(message, kind: kind, depth: depth, mark: mark)
        if answerStreaming {
            afterAnswer.append(lines)
            return
        }
        standardError.write(lines + "\n")
        activityShown = true
    }

    /// Steps name the actor that took them ("Worker: Listing ."), unless the message already does; thoughts
    /// hang under their actor's lines and stay as the model wrote them.
    static func attributed(_ message: String, kind: StepKind, to actor: String?) -> String {
        guard let actor, kind != .thought else { return message }
        // "Thinker: thinking", "Thinker → tools", "Subagent splitting …" already say who.
        let base = actor.split(separator: " ").first.map(String.init) ?? actor
        return message.hasPrefix(base) ? message : "\(actor): \(message)"
    }

    /// Hand-offs between actors: "Chat → Thinker: Thinking" when a child starts, "Thinker → Chat: completed" with
    /// its model use when it returns, both at the parent's depth. The root (the chat turn) is the footer's to summarize.
    private func trace(_ event: SessionEvent, title: String, kind: TaskKind, parentID: TaskID?, state: String, attempt: Int) {
        guard let id = event.taskID else { return }
        let parent = parentID.flatMap { actors[$0] }
        if actors[id] == nil {
            var name = Self.actorName(kind, parentName: parent?.name)
            if Self.fansOut(name) {
                let key = "\(parentID.map { "\($0)" } ?? "")/\(name)"
                siblings[key, default: 0] += 1
                // A subagent's own parts are numbered under it ("Subagent 1.2"), not as new siblings.
                if let parent, parent.name.hasPrefix(name + " ") {
                    name = "\(parent.name).\(siblings[key]!)"
                } else {
                    name += " \(siblings[key]!)"
                }
            }
            actors[id] = Actor(name: name, depth: parent.map { $0.depth + 1 } ?? 0)
        }
        guard let actor = actors[id], let parent else { return }
        switch state {
        case "pending", "waitingForPermission", "waitingForChildren":
            break
        case "running":
            if actor.started == nil {
                actors[id]?.started = event.timestamp
                log("\(parent.name) → \(actor.name): \(Self.stripping(actor.name, from: title))", kind: .agent, depth: parent.depth, mark: ThinkingLog.handOff)
            } else if attempt > 1 {
                log("\(actor.name): retrying (attempt \(attempt))", depth: actor.depth)
            }
        default:
            var line = "\(actor.name) → \(parent.name): \(state)"
            if actor.generations > 0 {
                line += " · \(actor.generations) generation\(actor.generations == 1 ? "" : "s"), \(ThinkingLog.duration(actor.modelSeconds)) in the model"
            }
            if let started = actor.started { line += " · \(ThinkingLog.duration(event.timestamp.timeIntervalSince(started))) total" }
            log(line, kind: .agent, depth: parent.depth, mark: ThinkingLog.handBack(completed: state == "completed"))
        }
    }

    /// How the log names the actor of a task kind.
    static func actorName(_ kind: TaskKind, parentName: String?) -> String {
        switch kind {
        case WorkflowKind.chat: "Chat"
        case WorkflowKind.think: "Thinker"
        case WorkflowKind.worker: parentName?.hasPrefix("Worker") == true || parentName?.hasPrefix("Sub-worker") == true ? "Sub-worker" : "Worker"
        case WorkflowKind.selectTools: "ToolsSelector"
        case WorkflowKind.extract: "Subagent"
        case WorkflowKind.summarize: "Summarizer"
        case WorkflowKind.summarizeChunk: "Summarizer part"
        default: kind.rawValue
        }
    }

    /// Actors that run as several siblings at once, numbered in the log.
    static func fansOut(_ name: String) -> Bool {
        name == "Subagent" || name == "Sub-worker" || name == "Summarizer part"
    }

    /// The task title without a leading "Worker: " that repeats the actor's name.
    static func stripping(_ name: String, from title: String) -> String {
        let base = name.split(separator: " ").first.map(String.init) ?? name
        return title.hasPrefix(base + ": ") ? String(title.dropFirst(base.count + 2)) : title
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
            } else if !afterAnswer.isEmpty {
                standardOutput.write("\n")
            }
            // What happened while the answer streamed (the reply's own generation), under it and before the footer.
            answerStreaming = false
            if !afterAnswer.isEmpty {
                standardError.write(afterAnswer.joined(separator: "\n") + "\n")
                afterAnswer = []
            }
            ResultRendering.footer(result)
        }
    }
}
