import Foundation
import MinieCore

/// One run of the worker (ADR-0004, ADR-0005): its context is only the `WorkRequest`, never the conversation.
/// Deterministic grounding, then reason–act rounds whose calls run in parallel through the dispatcher and whose
/// large outputs are condensed by extraction subagents; a quick lookup runs the thinker's calls once instead.
struct WorkerRun {
    static let maxRounds = 5
    /// The harness plans subtasks once the scratchpad passes this share of its budget.
    static let pressureRatio = 0.7

    let context: TaskContext
    let request: WorkRequest
    let tools: ToolRunner
    let grounding: Grounding
    let subagents: Subagents
    /// The scratchpad (observations) shares roughly 40 % of the context window across all rounds.
    let observationBudget: Int
    private var scratchpad = Scratchpad()

    init(_ context: TaskContext, request: WorkRequest) async {
        let contextTokens = await context.contextSize()
        self.context = context
        self.request = request
        tools = ToolRunner(context)
        // An extraction subagent can read about half of its own fresh context window.
        subagents = Subagents(context: context, extractCapacity: TokenEstimate.bytes(forTokens: contextTokens / 2))
        observationBudget = TokenEstimate.bytes(forTokens: contextTokens * 2 / 5)
        grounding = Grounding(tools: tools, subagents: subagents, observationBudget: observationBudget)
    }

    private var goal: String { request.goal }

    mutating func run() async throws -> WorkOutcome {
        if request.mode == .quick { return try await quickLookup() }
        guard await grounding.run(goal: goal, requireMatches: request.requireMatches, into: &scratchpad) else {
            return WorkOutcome(report: WorkReport(status: .notApplicable))
        }
        let conclusion = try await reason()
        let report = scratchpad.report(conclusion: conclusion, keepGrounding: RoutingRules.asksForListing(goal))
        return outcome(report)
    }

    private func outcome(_ report: WorkReport) -> WorkOutcome {
        WorkOutcome(report: report, warnings: scratchpad.warnings, sources: scratchpad.sources.deduplicated())
    }

    // MARK: Quick lookup

    /// The thinker already chose the calls: run them once in parallel, condense, report. No grounding and no
    /// reasoning rounds; the chat agent (or the headless display) makes the answer.
    private mutating func quickLookup() async throws -> WorkOutcome {
        let calls = scratchpad.admitting(request.calls.compactMap { $0.validated() }.filter { !$0.tool.isMutating }, limit: WorkerStep.maxParallelCalls)
        guard !calls.isEmpty else {
            return WorkOutcome(report: WorkReport(status: .failed, problems: ["The quick lookup named no usable read-only tool."]))
        }
        let share = await subagents.rawLimit(share: max(400, observationBudget / calls.count))
        try await runInParallel(calls, share: share, thought: nil)
        await subagents.condense(&scratchpad, goal: goal)
        return outcome(scratchpad.report(conclusion: nil, keepGrounding: true))
    }

    // MARK: Reason–act rounds

    /// Runs rounds until the model answers, the budget or memory runs out, or a step cannot be used. Returns the
    /// model's conclusion when it chose `answer`. One generation stays reserved for the root's reply.
    private mutating func reason() async throws -> String? {
        var planned = false
        for _ in 0 ..< Self.maxRounds {
            guard await context.remainingBudget().generations >= 2 else { break }

            // Context monitor: when working memory runs short, plan the unresolved rest as subtasks for fresh
            // workers instead of squeezing more into this context (once per worker).
            if !planned, Double(scratchpad.usedBytes) > Double(observationBudget) * Self.pressureRatio, await subagents.canSplit(count: 1) {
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

            let splittable = await subagents.canSplit(count: 1)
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
                let calls = scratchpad.admitting(proposed, limit: WorkerStep.maxParallelCalls)
                guard !calls.isEmpty else {
                    scratchpad.stop(proposed.isEmpty ? "the model proposed no tool call." : "the model repeated a call that was already made.")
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
    private mutating func decide(canSplit: Bool) async throws -> WorkerStep? {
        let prompt = Prompts.workerStep(request, workingDirectory: tools.workingDirectory, scratchpad: scratchpad.promptEntries, canSplit: canSplit, constants: context.constants)
        let raw: JSONValue
        do {
            raw = try await context.generateStructured(prompt, schema: WorkerStep.schema(mayChange: request.mayChange))
        } catch let failure as TaskFailure where failure.code == .invalidStructuredOutput || failure.code == .budgetExceeded {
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

    private mutating func runInParallel(_ calls: [ToolCall], share: Int, thought: String?) async throws {
        await context.progress(calls.count == 1 ? calls[0].progressMessage : "Running \(calls.count) tools in parallel: " + calls.map(\.signature).joined(separator: ", "), kind: .tool)
        let attempts = await tools.attemptInParallel(calls, limit: share)
        try Task.checkCancellation()
        for (index, (call, attempt)) in zip(calls, attempts).enumerated() {
            scratchpad.record(call, attempt, thought: index == 0 ? thought : nil)
        }
    }

    /// Changes run one at a time in the order given ("create folder, then write into it").
    private mutating func runInOrder(_ calls: [ToolCall], share: Int, thought: String?) async throws {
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
            let text = try await context.generateText(Prompts.fileContent(request, path: call.path, known: scratchpad.knownFacts(limit: 1_500)))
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
