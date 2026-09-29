import Foundation
import MinieCore

/// The worker (ADR-0004, ADR-0005, ADR-0008): takes a task and solves it, with sub-workers when the task has
/// independent parts. Its context is only the `WorkRequest`, never the conversation. It asks the `ToolsSelector`
/// which tools the task needs (a parent's selection is inherited), splits a multi-part task into sub-workers that
/// run in parallel, and otherwise does the work itself: deterministic grounding, then reason–act rounds whose calls
/// cross the vetting gate and run in parallel through the dispatcher, with large outputs condensed by extraction
/// subagents and a context monitor that hands the unresolved rest to fresh sub-workers.
final class WorkerAgent: LocalAgent, @unchecked Sendable {
    static let maxRounds = 5
    /// The harness plans subtasks once the scratchpad passes this share of its budget.
    static let pressureRatio = 0.7

    private(set) var request: WorkRequest
    let tools: ToolRunner
    let grounding: Grounding
    let subagents: Subagents
    /// The scratchpad (observations) shares roughly 40 % of the context window across all rounds.
    let observationBudget: Int
    /// The gate every call crosses before it runs.
    private(set) var vetting: CallVetting
    /// What the worker may call: the selected tools plus the file tools, within its change intent.
    private(set) var offered: [AgentTool]
    private var scratchpad = Scratchpad()

    init(_ context: TaskContext, request: WorkRequest) async {
        let contextTokens = await context.contextSize()
        self.request = request
        tools = ToolRunner(context)
        // An extraction subagent can read about half of its own fresh context window.
        subagents = Subagents(context: context, extractCapacity: TokenEstimate.bytes(forTokens: contextTokens / 2))
        observationBudget = TokenEstimate.bytes(forTokens: contextTokens * 2 / 5)
        grounding = Grounding(tools: tools, subagents: subagents, observationBudget: observationBudget)
        offered = AgentTool.offered(for: request)
        vetting = Self.vetting(context, request: request, offered: offered)
        super.init(context, role: context.task.depth > 1 ? "Sub-worker" : "Worker")
    }

    private static func vetting(_ context: TaskContext, request: WorkRequest, offered: [AgentTool]) -> CallVetting {
        CallVetting(workingDirectory: context.workingDirectory,
                    allowed: Set(offered).intersection(CallVetting.allowed(mayChange: request.mayChange, readOnly: false)),
                    roots: context.policy.workspaceRoots,
                    request: ([context.request.text, request.goal] + request.context).joined(separator: "\n"))
    }

    private var goal: String { request.goal }

    func run() async throws -> WorkOutcome {
        // Routed only by an identifier: first check deterministically whether this folder defines it, before any
        // generation is spent on tools ("What is SwiftUI?" with SwiftUI only mentioned in the docs ends here).
        if request.requireMatches {
            guard await grounding.run(goal: goal, requireMatches: true, into: &scratchpad) else {
                return WorkOutcome(report: WorkReport(status: .notApplicable))
            }
            await selectTools()
        } else {
            await selectTools()
            if let subtasks = await splitUpFront() {
                // Independent parts go to sub-workers in parallel; their reports are merged into this one.
                scratchpad.append(contentsOf: await subagents.runSubtasks(subtasks, parent: request))
                return outcome(scratchpad.report(conclusion: nil, keepGrounding: false))
            }
            _ = await grounding.run(goal: goal, requireMatches: false, into: &scratchpad)
        }
        let conclusion: String?
        do {
            conclusion = try await reason()
        } catch let failure as TaskFailure {
            // A model or tool failure ends the rounds, never the findings: what was gathered so far is reported.
            scratchpad.stop(failure.message)
            conclusion = nil
        }
        let report = scratchpad.report(conclusion: conclusion, keepGrounding: RoutingRules.asksForListing(goal))
        return outcome(report)
    }

    /// Only a worker that is not itself a subtask hands work to sub-workers. A sub-worker that split again
    /// multiplied the work (three sub-workers, one of them splitting into three more, each re-reading the same files).
    private var maySplit: Bool { !request.isSubtask }

    private func outcome(_ report: WorkReport) -> WorkOutcome {
        WorkOutcome(report: report, warnings: scratchpad.warnings, sources: scratchpad.sources.deduplicated())
    }

    // MARK: Tools and planning

    /// Asks the `ToolsSelector` which tools this task needs, unless a parent already selected them or the budget
    /// cannot pay for it (then every tool the change intent allows is offered, as before).
    private func selectTools() async {
        guard request.tools.isEmpty, await affords(generations: 1, reserve: 3) else { return }
        let selected = try? await delegate(WorkflowKind.selectTools, key: "select", title: "Select tools",
                                           input: ToolSelectRequest(query: goal, mayChange: request.mayChange), as: ToolSelection.self)
        guard let tools = selected?.output?.tools, !tools.isEmpty else { return }
        request.tools = tools
        offered = AgentTool.offered(for: request)
        vetting = Self.vetting(context, request: request, offered: offered)
    }

    /// Words that suggest a task has independent parts; only then is a planning generation spent.
    private static let partMarkers = [" and ", ", ", "; ", " then ", " both ", " each ", " compare", " also "]

    static func looksMultiPart(_ goal: String) -> Bool {
        let text = " " + goal.lowercased() + " "
        return partMarkers.contains(where: text.contains)
    }

    /// For a task that looks like several parts, one guided generation decides whether to split it; two or three
    /// self-contained subtasks go to sub-workers. Nil when the task is one piece of work, the wording does not
    /// suggest parts, or the depth or budget cannot pay for sub-workers.
    private func splitUpFront() async -> [String]? {
        guard maySplit, Self.looksMultiPart(goal), await subagents.canSplit(count: 2), await affords(generations: 1, reserve: 5) else { return nil }
        let plan = await generate(Prompts.split(request), schema: PlanOutput.schema, as: PlanOutput.self)
        let subtasks = plan?.namedSubtasks ?? []
        guard subtasks.count >= 2, await subagents.canSplit(count: subtasks.count) else { return nil }
        await announce("splitting the task for \(subtasks.count) sub-workers")
        return subtasks
    }

    // MARK: Reason–act rounds

    /// Runs rounds until the model answers, the budget or memory runs out, or a step cannot be used. Returns the
    /// model's conclusion when it chose `answer`. One generation stays reserved for the root's reply.
    private func reason() async throws -> String? {
        var planned = false
        for _ in 0 ..< Self.maxRounds {
            guard await context.remainingBudget().generations >= 2 else { break }

            // Context monitor: when working memory runs short, plan the unresolved rest as subtasks for fresh
            // workers instead of squeezing more into this context (once per worker).
            if !planned, maySplit, Double(scratchpad.usedBytes) > Double(observationBudget) * Self.pressureRatio, await subagents.canSplit(count: 1) {
                planned = true
                await context.progress("Working memory \(scratchpad.usedBytes * 100 / max(1, observationBudget))% full; planning subtasks", kind: .agent)
                if let subtasks = await subagents.plan(request, known: scratchpad.knownFacts(limit: 1_200)) {
                    scratchpad.abbreviateRawOutputs()
                    scratchpad.append(contentsOf: await subagents.runSubtasks(subtasks, parent: request))
                    continue
                }
            }

            scratchpad.compact(to: observationBudget)
            let remaining = observationBudget - scratchpad.usedBytes
            guard remaining > 400 else { scratchpad.stop("working memory is full."); break }

            // Splitting mid-run follows the same rule as up front: only a task that looks like several parts. A
            // one-file create split three ways had its sub-workers race to write the same file.
            let splittable = maySplit && Self.looksMultiPart(goal) ? await subagents.canSplit(count: 1) : false
            guard let decision = try await decide(canSplit: splittable) else { break }
            switch decision.action {
            case .answer:
                // The model's conclusion is the one place the evidence is weighed together; keep it for the reply.
                guard !decision.thoughtText.isEmpty else { return nil }
                await context.progress(decision.thoughtText, kind: .thought)
                return decision.thoughtText
            case .split:
                let subtasks = decision.namedSubtasks
                guard splittable, !subtasks.isEmpty, await subagents.canSplit(count: subtasks.count) else {
                    scratchpad.stop(subtasks.isEmpty ? "the model proposed no tool call." : "the budget does not allow more subtasks.")
                    return nil
                }
                if !decision.thoughtText.isEmpty { await context.progress(decision.thoughtText, kind: .thought) }
                scratchpad.append(contentsOf: await subagents.runSubtasks(subtasks, parent: request))
            case .callTools:
                let proposed = decision.runnableCalls
                let rejectedBefore = scratchpad.rejections
                let calls = await vetted(proposed, thought: decision.thoughtText)
                guard !calls.isEmpty else {
                    // Rejected calls are in the scratchpad with the reason, so the model gets one more round to
                    // correct them; repeating a rejected or finished call stops the loop.
                    if scratchpad.rejections > rejectedBefore, scratchpad.rejections <= Self.maxRejections { continue }
                    scratchpad.stop(proposed.isEmpty ? "the model proposed no tool call." : scratchpad.rejections > rejectedBefore ? "the model kept proposing calls that cannot run." : "the model repeated a call that was already made.")
                    return nil
                }
                if !decision.thoughtText.isEmpty { await context.progress(decision.thoughtText, kind: .thought) }
                let share = await subagents.rawLimit(share: max(400, remaining / calls.count))
                if calls.contains(where: { $0.tool.isMutating }) {
                    try await runInOrder(calls, share: share, thought: decision.thoughtText)
                } else {
                    try await runInParallel(calls, share: share, thought: decision.thoughtText)
                }
                await subagents.condense(&scratchpad, goal: goal)
            }
        }
        return nil
    }

    /// One guided generation for the next step; nil (with a warning) when the model's output cannot be used or
    /// the budget ends.
    private func decide(canSplit: Bool) async throws -> WorkerStep? {
        let prompt = Prompts.workerStep(request, workingDirectory: tools.workingDirectory, scratchpad: scratchpad.promptEntries, canSplit: canSplit, constants: context.constants)
        let raw: JSONValue
        do {
            raw = try await context.generateStructured(prompt, schema: WorkerStep.schema(tools: offered, mayChange: request.mayChange))
        } catch let failure as TaskFailure {
            // Any model failure (invalid output, timeout, busy, budget) stops the rounds with a warning; the caller
            // still reports what was found.
            scratchpad.stop(failure.message)
            return nil
        }
        guard let decision = try? raw.decode(WorkerStep.self) else {
            scratchpad.stop("the model's next step could not be understood.")
            return nil
        }
        return decision
    }

    // MARK: Running calls

    /// Rejections the model may correct before the loop stops.
    static let maxRejections = 3

    /// Calls that pass the vetting gate and were not made before, at most `maxParallelCalls`. Each rejected call is
    /// recorded as a failed observation with its reason, so the model sees why and the report lists it.
    private func vetted(_ calls: [ToolCall], thought: String?) async -> [ToolCall] {
        var passed: [ToolCall] = []
        for call in calls {
            switch vetting.vet(call) {
            case .success(let call):
                if scratchpad.admit(call) { passed.append(call) }
            case .failure(let rejection):
                guard scratchpad.admit(rejection.call) else { continue }
                await context.progress(rejection.message, kind: .note)
                scratchpad.reject(rejection, thought: thought)
            }
            if passed.count == WorkerStep.maxParallelCalls { break }
        }
        return passed
    }

    private func runInParallel(_ calls: [ToolCall], share: Int, thought: String?) async throws {
        await context.progress(calls.count == 1 ? calls[0].progressMessage : "Running \(calls.count) tools in parallel: " + calls.map(\.signature).joined(separator: ", "), kind: .tool)
        let attempts = await tools.attemptInParallel(calls, limit: share)
        try Task.checkCancellation()
        for (index, (call, attempt)) in zip(calls, attempts).enumerated() {
            scratchpad.record(call, attempt, thought: index == 0 ? thought : nil)
        }
    }

    /// Changes run one at a time in the order given ("create folder, then write into it").
    private func runInOrder(_ calls: [ToolCall], share: Int, thought: String?) async throws {
        for (index, var call) in calls.enumerated() {
            if call.tool == .createFile, call.content.isEmpty {
                switch await writeContent(for: call) {
                case .success(let content): call.content = content
                case .failure(let failure):
                    scratchpad.record(call, .failure(failure), thought: index == 0 ? thought : nil)
                    continue
                }
            }
            await context.progress(call.progressMessage, kind: .tool)
            scratchpad.record(call, await tools.attempt(call, limit: share), thought: index == 0 ? thought : nil)
        }
        try Task.checkCancellation()
    }

    /// File text is written in its own generation: it gets a full output budget instead of squeezing into the
    /// decision, and the user approves exactly the text that was written.
    private func writeContent(for call: ToolCall) async -> Result<String, TaskFailure> {
        // One generation for the text and one for the root's reply must remain.
        guard await context.remainingBudget().generations >= 2 else {
            return .failure(TaskFailure(.budgetExceeded, "Not enough budget left to write the content of \(call.path)."))
        }
        await context.progress("Writing the content of \(call.path)", kind: .tool)
        do {
            // Only facts: status and problem records are not file material (they leaked into files as "S done").
            let text = try await context.generateText(Prompts.fileContent(request, path: call.path, known: scratchpad.facts(limit: 1_500)))
            let content = text.strippingCodeFence
            guard !content.isEmpty else { return .failure(TaskFailure(.invalidStructuredOutput, "The model wrote no content for \(call.path).")) }
            return .success(content)
        } catch let failure as TaskFailure {
            return .failure(failure)
        } catch {
            return .failure(TaskFailure(.toolExecutionFailed, "Writing the content of \(call.path) was cancelled or failed."))
        }
    }
}
