import Foundation
import MinieCore

/// The child tasks a worker spawns (ADR-0005): extraction subagents that condense large outputs in fresh
/// contexts, and sub-workers for subtasks. Each runs only when the session budget pays for it while still
/// leaving a decision and the reply; depth is bounded by the session policy.
struct Subagents {
    let context: TaskContext
    /// Bytes one extraction subagent can read in its own window.
    let extractCapacity: Int

    /// The one affordability rule: `count` children fit when the tree has `depthBelow` more levels, every child's
    /// generations and tasks are covered, and `reserve` generations (a decision plus the reply) remain.
    func affords(children count: Int, generationsEach: Int = 1, tasksEach: Int = 1, depthBelow: Int = 1, reserve: Int = 2) async -> Bool {
        guard context.task.depth + depthBelow <= context.policy.budget.maxDepth else { return false }
        let left = await context.remainingBudget()
        return left.generations - count * generationsEach >= reserve && left.tasks >= count * tasksEach
    }

    /// Whether `count` extraction subagents fit the budget while keeping a decision and the reply.
    func canCondense(count: Int) async -> Bool {
        await affords(children: count)
    }

    /// Sub-workers need a level for themselves and one for their extractors, and about two generations each.
    func canSplit(count: Int) async -> Bool {
        await affords(children: count, generationsEach: 2, tasksEach: 2, depthBelow: 2)
    }

    /// How many extractor windows one large output may span: several when the budget can pay for an extractor
    /// splitting it across child extractors (and the extractor's own task and generation), else one.
    func extractionWindows() async -> Int {
        await affords(children: ExtractHandler.maxChunks + 2, depthBelow: 2) ? ExtractHandler.maxChunks : 1
    }

    /// Raw size to fetch for a call: what subagents can condense (several windows when the budget allows
    /// recursive extraction), otherwise what the scratchpad share itself can hold.
    func rawLimit(share: Int) async -> Int {
        guard await canCondense(count: 1) else { return share }
        return max(share, extractCapacity * (await extractionWindows()))
    }

    /// Hands each large, not yet condensed output to its own extraction subagent (child tasks, run concurrently,
    /// each with a fresh context) and replaces it in the scratchpad with the facts that came back.
    func condense(_ scratchpad: inout Scratchpad, goal: String) async {
        let pending = scratchpad.observations.indices.filter { scratchpad.observations[$0].needsCondensing }
        guard !pending.isEmpty else { return }
        var affordable: [Int] = []
        for index in pending where await canCondense(count: affordable.count + 1) {
            affordable.append(index)
        }
        guard !affordable.isEmpty else { return }
        let windows = await extractionWindows()
        let specs = affordable.map { index -> TaskSpec in
            let observation = scratchpad.observations[index]
            let message = ExtractRequest(
                goal: goal,
                label: observation.name,
                source: observation.source ?? observation.name,
                text: observation.text.clipped(to: extractCapacity * windows)
            )
            return TaskSpec(key: "extract\(index)", kind: WorkflowKind.extract, title: "Condense \(observation.name)", input: (try? JSONValue.encode(message)) ?? .null)
        }
        await context.progress(affordable.count == 1
            ? "Subagent condensing \(scratchpad.observations[affordable[0]].name) (\(scratchpad.observations[affordable[0]].text.utf8.count / 1024 + 1) KB)"
            : "\(affordable.count) subagents condensing large results in parallel", kind: .agent)
        let results = (try? await context.runChildren(specs)) ?? [:]
        for index in affordable {
            let original = scratchpad.observations[index].text
            let name = scratchpad.observations[index].name
            guard let result = results["extract\(index)"], result.status == .completed, let extract = result.value?.decoded(Extract.self) else {
                // A failed extraction is not silent: the beginning of the text stays as a raw finding and the
                // reply can say what could not be read.
                let reason = results["extract\(index)"]?.failures.first?.message ?? "the extraction subagent did not finish"
                scratchpad.warn("extractionFailed", "\(name) could not be condensed (\(reason)); only its beginning was kept.")
                scratchpad.condensed(at: index, facts: [], text: "[a subagent could not condense \(original.utf8.count) bytes; beginning kept]\n" + original.clipped(to: 600))
                continue
            }
            // A small extractor produces false "nothing relevant" verdicts; a short raw head lets the worker and
            // the reply judge for themselves instead of losing the file entirely.
            let text = extract.facts.isEmpty
                ? "[subagent: nothing relevant to the goal in \(original.utf8.count) bytes; beginning kept]\n" + original.clipped(to: 300)
                : "[condensed by a subagent from \(original.utf8.count) bytes]\n" + extract.facts.map(\.rendered).joined(separator: "\n")
            scratchpad.condensed(at: index, facts: extract.facts, text: text)
        }
    }

    /// Asks the model to plan the unresolved rest as subtasks; nil when the generation fails or names none.
    func plan(_ request: WorkRequest, known: [String]) async -> [String]? {
        guard let raw = try? await context.generateStructured(Prompts.plan(request, known: known), schema: PlanOutput.schema),
              let output = try? raw.decode(PlanOutput.self) else { return nil }
        let subtasks = output.namedSubtasks
        return subtasks.isEmpty ? nil : subtasks
    }

    /// Queues subtasks as child workers (fresh contexts, run concurrently by the dispatcher) and turns each
    /// `WorkReport` into one compact observation.
    func runSubtasks(_ subtasks: [String], parent: WorkRequest) async -> [Observation] {
        // Sub-workers inherit the parent's selected tools: their subtasks are narrower, and selecting again would
        // cost every sub-worker a generation.
        let requests = subtasks.map { WorkRequest(goal: $0, context: ["part of: \(parent.goal.singleLine)"], mayChange: parent.mayChange, tools: parent.tools, isSubtask: true) }
        await context.progress("Queued \(requests.count) subtask\(requests.count == 1 ? "" : "s") for fresh workers", kind: .agent)
        let specs = requests.enumerated().map { index, request in
            TaskSpec(key: "sub\(index)", kind: WorkflowKind.worker, title: "Subtask: \(request.goal.singleLine)", input: (try? JSONValue.encode(request)) ?? .null)
        }
        let results = (try? await context.runChildren(specs)) ?? [:]
        return requests.enumerated().map { index, request in
            let label = "subtask(\(request.goal.singleLine))"
            guard let report = results["sub\(index)"]?.value?.decoded(WorkReport.self) else {
                return Observation(origin: .subtask(label: label), text: "Not available: the subtask did not finish.", failed: true)
            }
            // The sub-worker's conclusion is its answer; it leads its facts so the merge keeps it.
            let conclusion = report.conclusion.map(\.trimmed).flatMap { $0.isEmpty ? nil : Finding($0, source: "subtask: \(request.goal.singleLine)") }
            return Observation(
                origin: .subtask(label: label),
                text: report.rendered(limit: 1_000),
                facts: (conclusion.map { [$0] } ?? []) + report.findings,
                blocked: report.status == .partial,
                changes: report.changes,
                problems: report.problems
            )
        }
    }
}
