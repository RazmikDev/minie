import Foundation

/// Session-wide limits (spec §11.2). Initial tunable defaults, not claims about model capacity.
///
/// Model generations are unlimited by default (`nil`): the local model costs nothing per call. Tasks, tool calls,
/// depth and fan-out stay bounded: they keep recursion and loops finite. There is no session deadline; every
/// generation, tool call and approval has its own timeout.
public struct ExecutionBudget: Hashable, Sendable, Codable {
    public var maxTasks: Int
    /// Model generations for the whole session; nil means unlimited.
    public var maxGenerations: Int?
    public var maxToolCalls: Int
    public var maxDepth: Int
    public var maxChildrenPerTask: Int
    public var maxRetriesPerTask: Int
    public var defaultToolTimeout: Duration
    /// Longest one model generation may hold the model slot. Not a session limit: a stuck generation must not
    /// block every other actor queued behind the single slot, so it fails as a transient timeout and frees it.
    public var generationTimeout: Duration
    public var shellTimeout: Duration
    public var approvalTimeout: Duration

    public init(
        maxTasks: Int,
        maxGenerations: Int? = nil,
        maxToolCalls: Int,
        maxDepth: Int = 4,
        maxChildrenPerTask: Int = 8,
        maxRetriesPerTask: Int = 2,
        defaultToolTimeout: Duration = .seconds(30),
        generationTimeout: Duration = .seconds(120),
        shellTimeout: Duration = .seconds(60),
        approvalTimeout: Duration = .seconds(300)
    ) {
        self.maxTasks = maxTasks
        self.maxGenerations = maxGenerations
        self.maxToolCalls = maxToolCalls
        self.maxDepth = maxDepth
        self.maxChildrenPerTask = maxChildrenPerTask
        self.maxRetriesPerTask = maxRetriesPerTask
        self.defaultToolTimeout = defaultToolTimeout
        self.generationTimeout = generationTimeout
        self.shellTimeout = shellTimeout
        self.approvalTimeout = approvalTimeout
    }

    /// Every session's limits: how much work a turn may fan out into, with no limit on generations or time.
    public static let standard = ExecutionBudget(maxTasks: 32, maxToolCalls: 32)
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

/// What is left of the session's counters; actors use it to decide whether a child actor is affordable.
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
