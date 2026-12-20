import Foundation
import MinieCore

/// The worker (`WorkRequest` → `WorkReport`; ADR-0004, ADR-0005, ADR-0008, ADR-0011): takes a task and solves it, the same way whatever the
/// task is about. Its context is only the `WorkRequest`, never the conversation. It asks the tools selector which
/// tools the task needs (a parent's selection is inherited), grounds itself deterministically, then reasons in
/// rounds whose calls cross the vetting gate and run in parallel through the dispatcher. The model may hand
/// independent parts to sub-workers (`split`); large outputs are condensed by extractors, and a context
/// monitor hands the unresolved rest to fresh sub-workers when working memory runs short.
final class WorkerActor: LocalActor, TaskActor, @unchecked Sendable {
    static let name = "Worker"
    /// A worker that runs one part of a parent worker's task.
    static let subtaskName = "Sub-worker"
    /// A worker may have changed the Mac before it failed, so it is never simply run again.
    static let retrySafety = RetrySafety.requiresReconciliation
    private static let maxRounds = 5
    /// The harness plans subtasks once the scratchpad passes this share of its budget.
    private static let pressureRatio = 0.7

    private var request: WorkRequest
    private let tools: ToolRunner
    private let grounding: Grounding
    private let children: ChildActors
    /// The scratchpad (observations) shares roughly 40 % of the context window across all rounds.
    private let observationBudget: Int
    /// The gate every call crosses before it runs.
    private var vetting: CallVetting
    /// What the worker may call: the selected tools plus the file tools, within its change intent.
    private var offered: [ActorTool]
    private var scratchpad = Scratchpad()

    init(_ context: TaskContext, request: WorkRequest) async {
        let contextTokens = await context.contextSize()
        var request = request
        if request.isSubtask || Self.adviceOnly(context.request.text) { request.mayChange = false }
        self.request = request
        tools = ToolRunner(context)
        // An extractor can read about half of its own fresh context window.
        children = ChildActors(context: context, extractCapacity: TokenEstimate.bytes(forTokens: contextTokens / 2))
        observationBudget = TokenEstimate.bytes(forTokens: contextTokens * 2 / 5)
        grounding = Grounding(tools: tools, children: children, observationBudget: observationBudget)
        offered = ActorTool.offered(for: request)
        vetting = Self.vetting(context, request: request, offered: offered)
        super.init(context, role: request.isSubtask ? Self.subtaskName : Self.name)
    }

    /// An explicit request for instructions or a prohibition cannot become an approved action
    /// just because a rewritten goal lost the qualification.
    private static func adviceOnly(_ message: String) -> Bool {
        message.trimmed.range(of: #"^(?:please\s+)?(?:how (?:can|could|do|would|should) I |(?:do not|don't|never) (?:move|copy|rename|change|edit|create|run|delete)\b)"#,
                              options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A worker started by a worker is a sub-worker, one of several siblings the trace numbers.
    static func traceName(under parent: String?) -> ActorName {
        let underWorker = parent.map { $0.hasPrefix(name) || $0.hasPrefix(subtaskName) } ?? false
        return underWorker ? ActorName(subtaskName, fansOut: true) : ActorName(name, fansOut: false)
    }

    private static func vetting(_ context: TaskContext, request: WorkRequest, offered: [ActorTool]) -> CallVetting {
        CallVetting(workingDirectory: context.workingDirectory,
                    allowed: Set(offered).intersection(CallVetting.allowed(mayChange: request.mayChange, readOnly: false)),
                    roots: context.policy.workspaceRoots,
                    request: ([context.request.text, request.goal] + request.context).joined(separator: "\n"),
                    readOnly: request.isSubtask || adviceOnly(context.request.text), originalMessage: context.request.text)
    }

    private var goal: String { request.goal }

    func run() async throws -> ActorOutcome<WorkReport> {
        // Only the original request can supply the operands. A worker's paraphrase cannot authorize a change.
        if request.mayChange, !request.isSubtask, let change = FileChange.parse(context.request.text) {
            return try await change.run(tools: tools, vetting: vetting)
        }
        await selectTools()
        await grounding.run(goal: goal, into: &scratchpad)
        let conclusion: String?
        do {
            conclusion = try await reason()
        } catch let failure as TaskFailure {
            // A model or tool failure ends the rounds, never the findings: what was gathered so far is reported.
            await stop(failure.message)
            conclusion = nil
        }
        // The orientation listing reaches the report only when nothing else was found: the model's own conclusion
        // carries what it read from the listing, and reciting the folder on top of real findings confused replies.
        var report = scratchpad.report(conclusion: conclusion, keepGrounding: false, listingRequest: request.isSubtask ? nil : context.request.text)
        if request.mayChange, report.status == .done, report.changes.isEmpty, report.commands.isEmpty {
            report.status = .partial
            report.problems.append("No change was applied.")
        }
        return outcome(report)
    }

    /// Only a worker that is not itself a subtask hands work to sub-workers. A sub-worker that split again
    /// multiplied the work (three sub-workers, one of them splitting into three more, each re-reading the same files).
    private var maySplit: Bool { !request.isSubtask && !request.mayChange }

    private func outcome(_ report: WorkReport) -> ActorOutcome<WorkReport> {
        ActorOutcome(value: report, status: report.status.completion, warnings: scratchpad.warnings, sources: scratchpad.sources.deduplicated())
    }

    /// Ends the rounds early: the report says so, and the log shows where control went.
    private func stop(_ reason: String) async {
        scratchpad.stop(reason)
        await decided("stop: \(reason)")
    }

    // MARK: Tools

    /// Asks the tools selector which tools this task needs, unless a parent already selected them. Without a pick,
    /// every tool the change intent allows is offered.
    private func selectTools() async {
        guard request.tools.isEmpty else { return }
        let selected = try? await delegate(ToolSelectRequest(query: goal, mayChange: request.mayChange), key: "select", title: "Select tools")
        guard let tools = selected?.response?.tools, !tools.isEmpty else { return }
        request.tools = tools
        offered = ActorTool.offered(for: request)
        vetting = Self.vetting(context, request: request, offered: offered)
    }

    // MARK: Reason–act rounds

    /// Runs rounds until the model answers, working memory runs out, or a step cannot be used. Returns the model's
    /// conclusion when it chose `answer`.
    private func reason() async throws -> String? {
        var planned = false
        var retryFeedback: String?
        for round in 1 ... Self.maxRounds {
            // Context monitor: when working memory runs short, plan the unresolved rest as subtasks for fresh
            // workers instead of squeezing more into this context (once per worker).
            if !planned, maySplit, Double(scratchpad.usedBytes) > Double(observationBudget) * Self.pressureRatio, await children.canSplit(count: 1) {
                planned = true
                await context.progress("Working memory \(scratchpad.usedBytes * 100 / max(1, observationBudget))% full; planning subtasks", kind: .actor)
                if let subtasks = await planRemaining(known: scratchpad.knownFacts(limit: 1_200)) {
                    await decided("hand the rest to \(subtasks.count) sub-worker\(subtasks.count == 1 ? "" : "s")")
                    scratchpad.abbreviateRawOutputs()
                    scratchpad.append(contentsOf: await children.runSubtasks(subtasks, parent: request))
                    continue
                }
            }

            scratchpad.compact(to: observationBudget)
            let remaining = observationBudget - scratchpad.usedBytes
            guard remaining > 400 else { await stop("working memory is full."); break }

            // The model may hand independent parts to sub-workers whenever the tree and budget allow it; the step
            // prompt tells it never to split one lookup or work on a single file.
            let splittable = maySplit && !planned ? await children.canSplit(count: 1) : false
            guard let decision = try await decide(canSplit: splittable, retryFeedback: retryFeedback) else { break }
            if let reason = decision.emptyActionReason {
                guard retryFeedback == nil, round < Self.maxRounds else {
                    await stop(retryFeedback == nil ? "\(reason) in the final round." : "\(reason) on retry.")
                    return nil
                }
                retryFeedback = reason
                await announce("\(reason); retrying the worker step")
                continue
            }
            retryFeedback = nil
            switch decision.action {
            case .answer:
                // The model's conclusion is the one place the evidence is weighed together; keep it for the reply.
                guard !decision.thoughtText.isEmpty else { await decided("stop: the model answered without a conclusion"); return nil }
                await context.progress(decision.thoughtText, kind: .thought)
                await decided("answer (round \(round))")
                return decision.thoughtText
            case .split:
                let subtasks = decision.namedSubtasks
                guard splittable, await children.canSplit(count: subtasks.count) else {
                    await stop("the budget does not allow more subtasks.")
                    return nil
                }
                planned = true
                if !decision.thoughtText.isEmpty { await context.progress(decision.thoughtText, kind: .thought) }
                await decided("split into \(subtasks.count) sub-worker\(subtasks.count == 1 ? "" : "s") (round \(round))")
                scratchpad.append(contentsOf: await children.runSubtasks(subtasks, parent: request))
            case .callTools:
                let proposed = decision.runnableCalls
                let rejectedBefore = scratchpad.rejections
                let calls = await vetted(proposed, thought: decision.thoughtText)
                guard !calls.isEmpty else {
                    // Rejected calls are in the scratchpad with the reason, so the model gets one more round to
                    // correct them; repeating a rejected or finished call stops the loop.
                    if scratchpad.rejections > rejectedBefore, scratchpad.rejections <= Self.maxRejections { continue }
                    await stop(scratchpad.rejections > rejectedBefore ? "the model kept proposing calls that cannot run." : "the model repeated a call that was already made.")
                    return nil
                }
                if !decision.thoughtText.isEmpty { await context.progress(decision.thoughtText, kind: .thought) }
                await decided("tools (round \(round))")
                let share = await children.rawLimit(share: max(400, remaining / calls.count))
                // Order matters only when something may change; read-only commands (git status and git log
                // together) run in parallel like any other read.
                if calls.contains(where: { $0.tool.isMutating && !vetting.isReadOnlyCommand($0) }) {
                    try await runInOrder(calls, share: share, thought: decision.thoughtText)
                } else {
                    try await runInParallel(calls, share: share, thought: decision.thoughtText)
                }
                // Denial or a failed file change is terminal. Never retry through a different tool.
                if scratchpad.observations.contains(where: \.blocked) { return nil }
                await children.condense(&scratchpad, goal: goal)
                if round == Self.maxRounds { await decided("stop: all \(Self.maxRounds) rounds used") }
            }
        }
        return nil
    }

    /// One guided generation for the next step; nil (with a warning) when the model's output cannot be used.
    private func decide(canSplit: Bool, retryFeedback: String?) async throws -> WorkerStep? {
        let prompt = Prompts.workerStep(request, workingDirectory: tools.workingDirectory, scratchpad: scratchpad.promptEntries, canSplit: canSplit, constants: context.constants, retryFeedback: retryFeedback)
        do {
            return try await generate(prompt, schema: WorkerStep.schema(tools: offered, mayChange: request.mayChange, canSplit: canSplit), as: WorkerStep.self)
        } catch let failure as TaskFailure {
            // Any model failure (invalid output, timeout, busy) stops the rounds with a warning; the caller
            // still reports what was found.
            await stop(failure.message)
            return nil
        } catch let error where error is DecodingError || error is EncodingError {
            await stop("the model's next step could not be understood.")
            return nil
        }
    }

    /// When working memory runs short: the model plans the unresolved rest as subtasks (`worker.plan`); nil when
    /// the generation fails or names none.
    private func planRemaining(known: [String]) async -> [String]? {
        guard let plan = try? await generate(Prompts.plan(request, known: known), schema: PlanOutput.schema, as: PlanOutput.self) else { return nil }
        let subtasks = plan.namedSubtasks
        return subtasks.isEmpty ? nil : subtasks
    }

    // MARK: Running calls

    /// Rejections the model may correct before the loop stops.
    private static let maxRejections = 3

    /// Calls that pass the vetting gate and were not made before, at most `maxParallelCalls`. Each rejected call is
    /// recorded as a failed observation with its reason, so the model sees why and the report lists it.
    private func vetted(_ calls: [ToolCall], thought: String?) async -> [ToolCall] {
        var passed: [ToolCall] = []
        for call in calls {
            switch vetting.vet(call) {
            case .success(let call):
                if scratchpad.admit(call) {
                    passed.append(call)
                } else if scratchpad.failedBefore(call) {
                    // A failed call repeated unchanged fails again. Like a rejection, it goes back to the model with
                    // the reason, so the next round can correct the arguments instead of ending the rounds.
                    let rejection = CallVetting.Rejection(call, "it already ran and failed; read the error in its output and change the arguments, or try another call")
                    await context.progress(rejection.message, kind: .note)
                    scratchpad.reject(rejection, thought: thought)
                }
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
                    return
                }
            }
            await context.progress(call.progressMessage, kind: .tool)
            scratchpad.record(call, await tools.attempt(call, limit: share), thought: index == 0 ? thought : nil)
            if scratchpad.observations.last?.blocked == true { break }
        }
        try Task.checkCancellation()
    }

    /// File text is written in its own generation: it gets a full output budget instead of squeezing into the
    /// decision, and the user approves exactly the text that was written.
    private func writeContent(for call: ToolCall) async -> Result<String, TaskFailure> {
        await context.progress("Writing the content of \(call.path)", kind: .tool)
        do {
            // Only facts: status and problem records are not file material (they leaked into files as "S done").
            let text = try await generateText(Prompts.fileContent(request, path: call.path, known: scratchpad.facts(limit: 1_500)))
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
