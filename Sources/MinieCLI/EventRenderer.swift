import Foundation
import MinieCore
import MinieActors

/// Renders runtime events. Answer content goes to stdout; progress and diagnostics to stderr (spec §6.1).
/// JSON never contains escapes: it is one final object.
actor EventRenderer: EventSink {
    let format: OutputFormat
    let tree: DecisionTree?
    let onOutputClosed: @Sendable () -> Void
    private var streamedAnswer = false
    /// Thinking lines (progress) have been printed for this session and the answer has not started yet.
    private var activityShown = false
    /// The session's tasks as actors of the log, so every line is indented under the actor that produced it.
    private var actors: [TaskID: Actor] = [:]
    /// How many actors of one name a parent has started, to number parallel extractors ("Extractor 2").
    private var siblings: [String: Int] = [:]
    /// Log lines that arrived while the answer was streaming (the reply's own generation): shown after it.
    private var afterAnswer: [String] = []
    private var answerStreaming = false
    private var contextTools: [String] = []
    private var routeChosen = false
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    init(format: OutputFormat, tree: DecisionTree? = nil, onOutputClosed: @escaping @Sendable () -> Void) {
        self.format = format
        self.tree = tree
        self.onOutputClosed = onOutputClosed
    }

    func send(_ event: SessionEvent) async {
        // JSON writes only the final result, in `finish`.
        if format == .text { renderHuman(event) }
    }

    private func renderHuman(_ event: SessionEvent) {
        let actor = event.taskID.flatMap { actors[$0] }
        let depth = actor?.depth ?? 0
        if let tree {
            // Later system calls may be the lookup itself, e.g. a request for computer info.
            if !routeChosen, case .toolStarted(let name) = event.payload, actor?.kind == ActorKind.chat,
               name.hasPrefix("system.") {
                contextTools.append(name)
                return
            }
            if !contextTools.isEmpty {
                show(tree.step("Context · " + contextTools.joined(separator: " · "), depth: 0, mark: Style.blue("◌")))
                contextTools.removeAll()
            }
        }
        switch event.payload {
        case .sessionStarted:
            if let tree { show(tree.header()) }
        case .route(let choices, let selected, let reason):
            routeChosen = true
            if let tree { show(tree.branch(choices, selected: selected, reason: reason, depth: depth)) }
        case .toolStarted(let name):
            if let tree { show(tree.step(name, kind: .tool, depth: depth)) }
        case .outputDelta(let text, _):
            beginAnswer()
            streamedAnswer = true
            answerStreaming = true
            writeAnswer(text)
        case .progress(let message, let kind):
            if let tree {
                // The selected chat route has its own typed event. Never infer
                // a branch from free-form notes or display the model's scratch work.
                if kind == .thought || (kind == .decision && actor?.kind == ActorKind.thinker)
                    || (kind == .actor && actor?.kind == ActorKind.chat) { return }
                if kind == .tool {
                    show(tree.step(message, kind: kind, depth: depth, mark: Style.magenta("◇")))
                    return
                }
                log(message, kind: kind, depth: depth)
                return
            }
            log(Self.attributed(message, kind: kind, to: actor?.name), kind: kind, depth: depth)
        case .taskStateChanged(let title, let kind, let parentID, let state, let attempt):
            trace(event, title: title, kind: kind, parentID: parentID, state: state, attempt: attempt)
        case .generation(let purpose, let queued, let seconds, let failure):
            if let id = event.taskID {
                actors[id]?.generations += 1
                actors[id]?.modelSeconds += seconds
            }
            if let tree {
                show(tree.generation(purpose, queued: queued, seconds: seconds, failure: failure, depth: depth))
                return
            }
            log(ThinkingLog.generation(actor: actor?.name ?? "Minie", purpose: purpose, queued: queued, seconds: seconds, failure: failure),
                depth: actor?.depth ?? 0, mark: ThinkingLog.generationMark(failed: failure != nil))
        case .warning(let warning):
            if let tree { show(tree.step(warning.message, kind: .actor, depth: depth, mark: Style.yellow("!"))); return }
            beginAnswer()
            standardError.write(Style.yellow("warning: \(warning.message)") + "\n")
        case .permissionResolved(_, let decision):
            if let tree {
                let denied = decision == .deny
                show(tree.step(denied ? "Permission denied" : "Permission granted", kind: .actor,
                               depth: depth, mark: denied ? Style.yellow("×") : Style.green("✓")))
                return
            }
            standardError.write(decision == .deny ? Style.dim("  ✗ denied") + "\n" : Style.green("  ✓ approved") + "\n")
        default:
            break
        }
    }

    // MARK: The actor trace

    /// A task of the session as the log shows it.
    private struct Actor {
        var name: String
        var kind: TaskKind
        var depth: Int
        var started: Date?
        var generations = 0
        var modelSeconds = 0.0
    }

    /// One thinking-log line (terminal only). While the answer streams, lines wait until it has ended.
    private func log(_ message: String, kind: StepKind = .note, depth: Int, mark: String? = nil) {
        guard standardError.isTerminal else { return }
        show(tree?.step(message, kind: kind, depth: depth, mark: mark)
             ?? ThinkingLog.lines(message, kind: kind, depth: depth, mark: mark))
    }

    private func show(_ lines: String) {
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
        // "Thinker: thinking", "Thinker → tools", "Extractor splitting …" already say who.
        let base = actor.split(separator: " ").first.map(String.init) ?? actor
        return message.hasPrefix(base) ? message : "\(actor): \(message)"
    }

    /// Hand-offs between actors: "Chat → Thinker: Thinking" when a child starts, "Thinker → Chat: completed" with
    /// its model use when it returns, both at the parent's depth. The root (the chat turn) is the footer's to summarize.
    private func trace(_ event: SessionEvent, title: String, kind: TaskKind, parentID: TaskID?, state: String, attempt: Int) {
        guard let id = event.taskID else { return }
        let parent = parentID.flatMap { actors[$0] }
        if actors[id] == nil {
            let traced = Actors.traceName(of: kind, under: parent?.name)
            var name = traced?.name ?? kind.rawValue
            if traced?.fansOut == true {
                let key = "\(parentID.map { "\($0)" } ?? "")/\(name)"
                siblings[key, default: 0] += 1
                // An extractor's own parts are numbered under it ("Extractor 1.2"), not as new siblings.
                if let parent, parent.name.hasPrefix(name + " ") {
                    name = "\(parent.name).\(siblings[key]!)"
                } else {
                    name += " \(siblings[key]!)"
                }
            }
            actors[id] = Actor(name: name, kind: kind, depth: parent.map { $0.depth + 1 } ?? 0)
        }
        guard let actor = actors[id], let parent else { return }
        switch state {
        case "pending":
            break
        case "running":
            if actor.started == nil {
                actors[id]?.started = event.timestamp
                if let tree { show(tree.actor(actor.name, depth: actor.depth)); return }
                log("\(parent.name) → \(actor.name): \(Self.stripping(actor.name, from: title))", kind: .actor, depth: parent.depth, mark: ThinkingLog.handOff)
            } else if attempt > 1 {
                log("\(actor.name): retrying (attempt \(attempt))", depth: actor.depth)
            }
        default:
            if let tree { show(tree.end(actor.name, state: state, depth: actor.depth)); return }
            var line = "\(actor.name) → \(parent.name): \(state)"
            if actor.generations > 0 {
                line += " · \(actor.generations) generation\(actor.generations == 1 ? "" : "s"), \(ThinkingLog.duration(actor.modelSeconds)) in the model"
            }
            if let started = actor.started { line += " · \(ThinkingLog.duration(event.timestamp.timeIntervalSince(started))) total" }
            log(line, kind: .actor, depth: parent.depth, mark: ThinkingLog.handBack(completed: state == "completed"))
        }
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
        standardError.write((tree?.answer ?? Style.dim("│")) + "\n")
        activityShown = false
    }

    /// Writes the final result: remaining answer text plus a summary on stderr, or one JSON object.
    func finish(_ result: SessionResult) {
        if tree == nil || result.output != nil { beginAnswer() }
        switch format {
        case .json:
            if let data = try? encoder.encode(result) {
                standardOutput.write(String(decoding: data, as: UTF8.self) + "\n")
            }
        case .text:
            if !streamedAnswer, let output = result.output {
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
            ResultRendering.footer(result, tree: tree != nil)
            if let tree { standardError.write(tree.footer(result)) }
        }
    }
}
