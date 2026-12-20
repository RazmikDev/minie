import Foundation
import MinieCore
import MinieTools

/// The thinker (`ThinkRequest` → `Decision`, ADR-0011 and ADR-0017). For a self-contained literal file
/// request the model can decide intent alone. Otherwise it reads what the chat sees (history, earlier work,
/// environment facts, the folder's entries), thinks it through and chooses the response strategy, one of three
/// actions the chat carries out: respond (answer now), tools (a few read-only lookups, then answer) or worker (a
/// self-contained task, then answer from its report). The thinker never runs a tool or answers the user itself.
///
/// The model thinks in passes (`think.decide`): each pass reasons, decides and says whether it needs another look;
/// the next pass sees the earlier thinking, up to `maxExtraPasses` extra passes, and the last one decides.
/// A change to this Mac needs a worker. For `tools` without literal operands the thinker writes the calls
/// in one more generation (`think.calls`) and vets them. If none
/// survive, the task goes to a worker.
final class ThinkerActor: LocalActor, TaskActor, @unchecked Sendable {
    static let name = "Thinker"
    /// Extra passes the model may ask for after the first.
    static let maxExtraPasses = 3

    private let request: ThinkRequest
    /// The chat's share of the window in the last decision prompt.
    private var contextUse: ContextUse?

    init(_ context: TaskContext, request: ThinkRequest) {
        self.request = request
        super.init(context, role: Self.name)
    }

    func run() async throws -> ActorOutcome<Decision> {
        ActorOutcome(value: await decide(request))
    }

    private func decide(_ request: ThinkRequest) async -> Decision {
        if request.history.isEmpty, let decision = await fileDecision(context.request.text) { return decision }
        var decision = await choose(request)
        decision.contextUse = contextUse
        // A worker has no clock and never sees the conversation: the dates its task names travel as the days they
        // mean. Without them a worker took today's commit for yesterday's.
        if var work = decision.work, let dates = await namedDates(in: [work.goal] + work.context) {
            work.context.append(dates)
            decision.work = work
        }
        return decision
    }

    /// Ask for one classification only when the original message already supplies all operands.
    /// Without agreement, use the normal decision with full context. No tool has run on this branch.
    private func fileDecision(_ message: String) async -> Decision? {
        let lookup = FileLookup.parse(message)
        guard lookup != nil || FileChange.parse(message) != nil else { return nil }
        let prompt = Prompts.fileIntent(message)
        guard let intent = try? await generate(prompt, schema: FileIntent.schema, as: FileIntent.self) else { return nil }
        let use = ContextUse(prompt, window: await contextTokens(), isFull: false)
        if let lookup, intent.action == .lookup {
            await decided("file search")
            var decision = Decision.tools([], goal: message, reason: "explicit file search")
            decision.fileLookup = lookup
            decision.contextUse = use
            return decision
        }
        guard lookup == nil, intent.action == .change else { return nil }
        await decided("file change")
        var decision = Decision.worker(WorkRequest(goal: message, mayChange: true), reason: "explicit file change")
        decision.contextUse = use
        return decision
    }

    private func choose(_ request: ThinkRequest) async -> Decision {
        let message = context.request.text
        guard let verdict = await consult(request, message: message) else {
            // No usable reading (the model failed): answering is the one action that cannot do
            // anything on the Mac, and the direct answer is told that nothing was looked up.
            return .respond("no usable decision")
        }
        guard verdict.hasUsableGoal(message: message, history: request.history) else {
            var fallback = Decision.respond("unusable task description")
            fallback.plainReply = true
            return fallback
        }
        let written = verdict.goal.trimmed
        let goal = written.isEmpty ? message : written
        // The user's own words travel along, so a lossy rewrite cannot drop the actual question.
        let workContext = goal == message ? [] : ["The user wrote: \(message.singleLine)"]

        if verdict.effectiveAction != .respond, !verdict.changesMac, let lookup = FileLookup.parse(message) {
            await decided("file search")
            var decision = Decision.tools([], goal: message, reason: "explicit file search")
            decision.fileLookup = lookup
            return decision
        }

        switch verdict.effectiveAction {
        case .respond:
            await decided("answer from the conversation")
            return .respond("model: answer directly")
        case .tools:
            // The original message anchors the location and the goal carries any dates the thinker resolved.
            let calls = await prepareLookup(goal: goal, dates: await namedDates(in: [goal]))
            if !calls.isEmpty {
                await decided("tools: \(calls.map(\.signature).joined(separator: ", "))")
                return .tools(calls, goal: goal, reason: "model: tools")
            }
            await decided("worker (no lookup fits)")
            return .worker(WorkRequest(goal: goal, context: workContext), reason: "no lookup fits")
        case .worker:
            let turned = verdict.action != .worker
            await decided(turned ? "worker (a change was asked for)" : "worker")
            return .worker(WorkRequest(goal: goal, context: workContext, mayChange: verdict.changesMac), reason: turned ? "change request" : "model: worker")
        }
    }

    // MARK: The model's decision, thought through

    /// One pass, then more while the model asks for them: each pass sees the earlier ones and says whether it needs
    /// another look (`think_more`). The last pass decides. Nil when the first pass cannot be used.
    private func consult(_ request: ThinkRequest, message: String) async -> ThinkerVerdict? {
        // What "here" contains (one deterministic read inside the workspace), so "which class handles retries?"
        // inside a Swift package is recognized as a question about this code.
        let entries = await folderEntries()
        guard var verdict = await pass(request, message: message, entries: entries, earlier: []) else { return nil }
        guard verdict.hasUsableGoal(message: message, history: request.history) else { return verdict }
        await thought(verdict.thoughtText)
        var passes = [verdict]
        while verdict.thinkMore, passes.count <= Self.maxExtraPasses {
            await announce("thinking again (\(passes.count + 1) of \(Self.maxExtraPasses + 1)), leaning \(verdict.effectiveAction.rawValue)")
            // A pass that cannot be used ends the thinking; the last usable one stands.
            guard let next = await pass(request, message: message, entries: entries, earlier: passes),
                  next.hasUsableGoal(message: message, history: request.history) else { break }
            if passes.contains(next) { break }
            await thought(next.thoughtText)
            verdict = next
            passes.append(next)
        }
        return verdict
    }

    /// One guided pass over the decision prompt, with the earlier passes' thinking in it; its thought is shown.
    private func pass(_ request: ThinkRequest, message: String, entries: [String], earlier: [ThinkerVerdict]) async -> ThinkerVerdict? {
        let prompt = await decisionPrompt(request, message: message, entries: entries, earlier: earlier)
        return try? await generate(prompt, schema: ThinkerVerdict.schema, as: ThinkerVerdict.self)
    }

    /// The decision prompt with as much of the chat as fits the window: the newest turns, with the results they
    /// were answered from.
    private func decisionPrompt(_ request: ThinkRequest, message: String, entries: [String], earlier: [ThinkerVerdict]) async -> ModelRequest {
        func prompt(_ history: [ChatTurn]) -> ModelRequest {
            Prompts.decide(message, history: history, memory: history.compactMap(\.found), environment: request.environment,
                           workingDirectory: context.workingDirectory, entries: entries, repository: Self.repositoryRoot(of: context.workingDirectory),
                           constants: context.constants,
                           earlier: earlier.map(\.rendered))
        }
        let window = await contextTokens()
        let history = ChatContext.recent(request.history, fitting: ChatContext.promptBudget(contextTokens: window), in: prompt)
        let decide = prompt(history)
        contextUse = ContextUse(decide, window: window, isFull: history.count < request.history.count)
        return decide
    }

    // MARK: The tools path

    /// The read-only calls for the goal, written in one generation over the lookup tools and vetted; empty when
    /// nothing usable came out.
    private func prepareLookup(goal: String, dates: String?) async -> [ToolCall] {
        let tools = ActorTool.lookupTools
        let prompt = Prompts.lookup(task: goal, message: context.request.text, dates: dates, tools: tools, workingDirectory: context.workingDirectory, entries: await folderEntries())
        guard let lookup = try? await generate(prompt, schema: LookupCalls.schema(tools: tools), as: LookupCalls.self) else { return [] }
        let vetting = CallVetting(workingDirectory: context.workingDirectory, allowed: CallVetting.allowed(mayChange: false, readOnly: true),
                                  roots: context.policy.workspaceRoots, request: context.request.text + "\n" + goal, readOnly: true)
        var calls: [ToolCall] = []
        var seen = Set<String>()
        for call in lookup.runnable(among: tools) {
            switch vetting.vet(call) {
            case .success(let call):
                if seen.insert(call.dedupeKey).inserted { calls.append(call) }
            case .failure(let rejection):
                await context.progress(rejection.message, kind: .note)
            }
        }
        return calls
    }

    /// The dates `texts` name, resolved (one deterministic lookup, never a prompt), as one line of task context.
    private func namedDates(in texts: [String]) async -> String? {
        let outcome = try? await context.invoke(DateResolverTool(), .init(text: texts.joined(separator: "\n")))
        guard let resolved = outcome?.value, !resolved.dates.isEmpty else { return nil }
        return "Dates in this task, resolved (use these exactly): \(resolved.summary)"
    }

    /// The Git repository the folder is in: the nearest folder upward holding `.git` (a folder, or a file in a
    /// worktree). The listing skips hidden entries, so without this "the changes" read as file contents.
    private static func repositoryRoot(of folder: String) -> String? {
        var url = URL(filePath: folder).standardizedFileURL
        while true {
            if FileManager.default.fileExists(atPath: url.appending(path: ".git").path) { return url.path }
            let parent = url.deletingLastPathComponent()
            guard parent.path != url.path else { return nil }
            url = parent
        }
    }

    /// The current folder's top-level entries (one deterministic read inside the workspace, never a prompt).
    private func folderEntries() async -> [String] {
        let listing = try? await context.invoke(ListDirectoryTool(), .init(path: context.workingDirectory, limit: 30))
        return listing?.value.entries.map(\.displayName) ?? []
    }
}
