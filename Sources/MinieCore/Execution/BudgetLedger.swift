import Foundation

/// Authoritative session counters (spec §11.2). Children draw from the same ledger; nothing resets it.
///
/// Owned by the dispatcher actor, so each reservation is atomic with respect to concurrently ready work.
struct BudgetLedger: Sendable {
    let limits: ExecutionBudget
    private(set) var usage = BudgetUsage()
    private var generationsByTask: [TaskID: Int] = [:]
    private var toolCallsByTask: [TaskID: Int] = [:]

    init(limits: ExecutionBudget) {
        self.limits = limits
    }

    /// Reserves `count` tasks at once, all or nothing.
    mutating func reserveTasks(_ count: Int) throws(TaskFailure) {
        guard usage.tasks + count <= limits.maxTasks else {
            throw exhausted("tasks", limit: limits.maxTasks)
        }
        usage.tasks += count
    }

    mutating func reserveGeneration(for task: MinieTask) throws(TaskFailure) {
        if let limit = limits.maxGenerations, usage.generations >= limit {
            throw exhausted("model generations", limit: limit)
        }
        if let taskLimit = task.budget.maxGenerations, generationsByTask[task.id, default: 0] >= taskLimit {
            throw exhausted("model generations for this task", limit: taskLimit)
        }
        usage.generations += 1
        generationsByTask[task.id, default: 0] += 1
    }

    mutating func reserveToolCall(for task: MinieTask) throws(TaskFailure) {
        guard usage.toolCalls < limits.maxToolCalls else {
            throw exhausted("tool invocations", limit: limits.maxToolCalls)
        }
        if let taskLimit = task.budget.maxToolCalls, toolCallsByTask[task.id, default: 0] >= taskLimit {
            throw exhausted("tool invocations for this task", limit: taskLimit)
        }
        usage.toolCalls += 1
        toolCallsByTask[task.id, default: 0] += 1
    }

    /// Whether `task` may make another attempt. Attempts are counted from 1; retries = attempts - 1.
    func canRetry(_ task: MinieTask) -> Bool {
        let limit = min(limits.maxRetriesPerTask, task.budget.maxRetries ?? .max)
        return task.attempt - 1 < limit
    }

    mutating func recordRetry() {
        usage.retries += 1
    }

    var remaining: BudgetRemaining {
        BudgetRemaining(
            // Unlimited reads as Int.max, so every "can we afford it" check passes without special cases.
            generations: limits.maxGenerations.map { max(0, $0 - usage.generations) } ?? .max,
            toolCalls: max(0, limits.maxToolCalls - usage.toolCalls),
            tasks: max(0, limits.maxTasks - usage.tasks)
        )
    }

    mutating func recordTokens(input: Int, output: Int) {
        usage.inputTokens += input
        usage.outputTokens += output
    }

    mutating func setElapsed(_ elapsed: Duration) {
        usage.elapsed = elapsed
    }

    private func exhausted(_ what: String, limit: Int) -> TaskFailure {
        TaskFailure(.budgetExceeded, "Session budget for \(what) (\(limit)) is exhausted.", details: ["limit": what], recovery: .permanent)
    }
}
