import Foundation

/// Execution depth profile (spec §21).
public enum ExecutionProfile: String, Hashable, Sendable, Codable, CaseIterable {
    case instant, standard, thorough
}

/// Session-wide limits (spec §11.2). Initial tunable defaults, not claims about model capacity.
public struct ExecutionBudget: Hashable, Sendable, Codable {
    public var deadline: Duration
    public var maxTasks: Int
    public var maxGenerations: Int
    public var maxToolCalls: Int
    public var maxDepth: Int
    public var maxChildrenPerTask: Int
    public var maxRetriesPerTask: Int
    public var defaultToolTimeout: Duration
    public var shellTimeout: Duration
    public var approvalTimeout: Duration

    public init(
        deadline: Duration,
        maxTasks: Int,
        maxGenerations: Int,
        maxToolCalls: Int,
        maxDepth: Int = 4,
        maxChildrenPerTask: Int = 8,
        maxRetriesPerTask: Int = 2,
        defaultToolTimeout: Duration = .seconds(30),
        shellTimeout: Duration = .seconds(60),
        approvalTimeout: Duration = .seconds(300)
    ) {
        self.deadline = deadline
        self.maxTasks = maxTasks
        self.maxGenerations = maxGenerations
        self.maxToolCalls = maxToolCalls
        self.maxDepth = maxDepth
        self.maxChildrenPerTask = maxChildrenPerTask
        self.maxRetriesPerTask = maxRetriesPerTask
        self.defaultToolTimeout = defaultToolTimeout
        self.shellTimeout = shellTimeout
        self.approvalTimeout = approvalTimeout
    }

    public static func profile(_ profile: ExecutionProfile) -> ExecutionBudget {
        switch profile {
        case .instant: ExecutionBudget(deadline: .seconds(60), maxTasks: 8, maxGenerations: 2, maxToolCalls: 8)
        case .standard: ExecutionBudget(deadline: .seconds(180), maxTasks: 32, maxGenerations: 12, maxToolCalls: 32)
        case .thorough: ExecutionBudget(deadline: .seconds(600), maxTasks: 64, maxGenerations: 32, maxToolCalls: 96)
        }
    }

    /// Returns a budget no larger than either operand in every dimension.
    public func tightened(by other: ExecutionBudget) -> ExecutionBudget {
        ExecutionBudget(
            deadline: min(deadline, other.deadline),
            maxTasks: min(maxTasks, other.maxTasks),
            maxGenerations: min(maxGenerations, other.maxGenerations),
            maxToolCalls: min(maxToolCalls, other.maxToolCalls),
            maxDepth: min(maxDepth, other.maxDepth),
            maxChildrenPerTask: min(maxChildrenPerTask, other.maxChildrenPerTask),
            maxRetriesPerTask: min(maxRetriesPerTask, other.maxRetriesPerTask),
            defaultToolTimeout: min(defaultToolTimeout, other.defaultToolTimeout),
            shellTimeout: min(shellTimeout, other.shellTimeout),
            approvalTimeout: min(approvalTimeout, other.approvalTimeout)
        )
    }
}

/// Per-task limits that only tighten the remaining session allowance.
public struct TaskBudget: Hashable, Sendable, Codable {
    public var maxGenerations: Int?
    public var maxToolCalls: Int?
    public var maxRetries: Int?
    public var timeout: Duration?

    public init(maxGenerations: Int? = nil, maxToolCalls: Int? = nil, maxRetries: Int? = nil, timeout: Duration? = nil) {
        self.maxGenerations = maxGenerations
        self.maxToolCalls = maxToolCalls
        self.maxRetries = maxRetries
        self.timeout = timeout
    }

    public static let unlimited = TaskBudget()
}

/// Consumption reported in the final result.
public struct BudgetUsage: Hashable, Sendable, Codable {
    public var tasks: Int = 0
    public var generations: Int = 0
    public var toolCalls: Int = 0
    public var retries: Int = 0
    public var elapsed: Duration = .zero
    public var inputTokens: Int = 0
    public var outputTokens: Int = 0

    public init() {}
}

/// Per-process concurrency ceilings (spec §17).
public struct ConcurrencyLimits: Hashable, Sendable {
    public var modelGenerations: Int
    public var readOnlyTools: Int
    public var mutatingTools: Int

    public init(modelGenerations: Int = 1, readOnlyTools: Int = 4, mutatingTools: Int = 1) {
        self.modelGenerations = modelGenerations
        self.readOnlyTools = readOnlyTools
        self.mutatingTools = mutatingTools
    }

    public static let `default` = ConcurrencyLimits()
}

/// What is left of the session's counters; agents use it to decide whether a subagent is affordable.
public struct BudgetRemaining: Hashable, Sendable {
    public var generations: Int
    public var toolCalls: Int
    public var tasks: Int

    public init(generations: Int, toolCalls: Int, tasks: Int) {
        self.generations = generations
        self.toolCalls = toolCalls
        self.tasks = tasks
    }
}
