import Foundation
import MinieCore
import MinieTools

/// The thinker as a dispatcher task: `ThinkRequest` → `Decision`.
public struct ThinkHandler: TaskHandler {
    public let kind = WorkflowKind.think
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let input = (try? context.task.input.decode(ThinkRequest.self)) ?? ThinkRequest()
        let decision = await ThinkerAgent(context).decide(input)
        return .completed(.structured(try JSONValue.encode(decision)))
    }
}

/// The thinker (spec §12: intent classifier + planner; ADR-0011). Every message is handled the same way, whatever
/// it is about: the model reads what the chat sees (the whole history, the results of earlier work, the
/// environment facts, the folder's entries), thinks it through and chooses the response strategy, one of three
/// actions the chat carries out: respond (answer now), tools (a few read-only lookups, then answer) or worker (a
/// self-contained task, then answer from its report). The thinker never runs a tool or answers the user itself.
///
/// The model thinks in passes (`think.decide`): each pass reasons, decides and says whether it needs another look;
/// the next pass sees the earlier thinking, up to `maxExtraPasses` extra passes, and the last one decides. No
/// wording rule routes a message: the model's reading is followed, and the one constraint the code adds is that a
/// change to this Mac needs a worker, since neither a direct answer nor a read-only lookup can make one. For `tools` the thinker writes the calls in one more generation (`think.calls`) and vets them; if none
/// survive, the task goes to a worker.
final class ThinkerAgent: LocalAgent, @unchecked Sendable {
    /// Extra passes the model may ask for after the first.
    static let maxExtraPasses = 3
    /// The chat's share of the window in the last decision prompt.
    private var contextUse: ContextUse?

    init(_ context: TaskContext) {
        super.init(context, role: "Thinker")
    }

    func decide(_ request: ThinkRequest) async -> Decision {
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

    private func choose(_ request: ThinkRequest) async -> Decision {
        let message = context.request.text
        guard let verdict = await consult(request, message: message) else {
            // No usable reading (no budget, or the model failed): answering is the one action that cannot do
            // anything on the Mac, and the direct answer is told that nothing was looked up.
            return .respond("no usable decision")
        }
        let written = verdict.goal.trimmed
        let goal = written.isEmpty ? message : written
        // The user's own words travel along, so a lossy rewrite cannot drop the actual question.
        let workContext = goal == message ? [] : ["The user wrote: \(message.singleLine)"]

        if request.forceAct {
            await decided("worker, as asked (--agent)")
            return .worker(WorkRequest(goal: goal, context: workContext, mayChange: verdict.changesMac), reason: "forced")
        }
        switch verdict.effectiveAction {
        case .respond:
            await decided("answer from the conversation")
            return .respond("model: answer directly")
        case .tools:
            // The calls are written from the goal alone: the days it names travel resolved, as for a worker.
            if let calls = await prepareLookup(goal: goal, dates: await namedDates(in: [goal])), !calls.isEmpty {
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
    /// another look (`think_more`). The last pass decides. With no budget for even one pass, nil.
    private func consult(_ request: ThinkRequest, message: String) async -> ThinkerVerdict? {
        guard await affords(generations: 1, reserve: 1) else { return nil }
        // What "here" contains (one deterministic read inside the workspace), so "which class handles retries?"
        // inside a Swift package is recognized as a question about this code.
        let entries = await folderEntries()
        guard var verdict = await pass(request, message: message, entries: entries, earlier: []) else { return nil }
        var passes = [verdict]
        while verdict.thinkMore, passes.count <= Self.maxExtraPasses, await affords(generations: 1, reserve: 2) {
            await announce("thinking again (\(passes.count + 1) of \(Self.maxExtraPasses + 1)), leaning \(verdict.effectiveAction.rawValue)")
            // A pass that cannot be used ends the thinking; the last usable one stands.
            guard let next = await pass(request, message: message, entries: entries, earlier: passes) else { break }
            verdict = next
            passes.append(next)
        }
        return verdict
    }

    /// One guided pass over the decision prompt, with the earlier passes' thinking in it; its thought is shown.
    private func pass(_ request: ThinkRequest, message: String, entries: [String], earlier: [ThinkerVerdict]) async -> ThinkerVerdict? {
        let prompt = await decisionPrompt(request, message: message, entries: entries, earlier: earlier)
        let verdict = await generate(prompt, schema: ThinkerVerdict.schema, as: ThinkerVerdict.self)
        if let verdict { await thought(verdict.thoughtText) }
        return verdict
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
        let history = ChatContext.recent(request.history, fitting: ChatAgent.promptBudget(contextTokens: window), in: prompt)
        let decide = prompt(history)
        contextUse = ContextUse(decide, window: window, isFull: history.count < request.history.count)
        return decide
    }

    // MARK: The tools path

    /// The read-only calls for the goal, written in one generation over the lookup tools and vetted. Nil when the
    /// budget cannot pay for it; empty when nothing usable came out.
    private func prepareLookup(goal: String, dates: String?) async -> [ToolCall]? {
        guard await affords(generations: 1, reserve: 1) else { return nil }
        let tools = AgentTool.lookupTools
        let prompt = Prompts.lookup(task: goal, dates: dates, tools: tools, workingDirectory: context.workingDirectory, entries: await folderEntries())
        guard let lookup = await generate(prompt, schema: LookupCalls.schema(tools: tools), as: LookupCalls.self) else { return [] }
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
    static func repositoryRoot(of folder: String) -> String? {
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
