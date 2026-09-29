import Foundation

/// Execution depth profile (spec §21).
public enum ExecutionProfile: String, Hashable, Sendable, Codable, CaseIterable {
    case instant, standard, thorough
}

/// Session-wide limits (spec §11.2). Initial tunable defaults, not claims about model capacity.
///
/// Model generations and the session deadline are unlimited by default (`nil`): the local model costs nothing per
/// call, and the system is being measured without them. They can still be set explicitly, and the ledger enforces
/// them when they are. Tasks, tool calls, depth and fan-out stay bounded: they keep recursion and loops finite.
public struct ExecutionBudget: Hashable, Sendable, Codable {
    /// Wall-clock limit for the whole session; nil means none.
    public var deadline: Duration?
    public var maxTasks: Int
    /// Model generations for the whole session; nil means unlimited.
    public var maxGenerations: Int?
    public var maxToolCalls: Int
    public var maxDepth: Int
    public var maxChildrenPerTask: Int
    public var maxRetriesPerTask: Int
    public var defaultToolTimeout: Duration
    /// Longest one model generation may hold the model slot. Not a session limit: a stuck generation must not
    /// block every other agent queued behind the single slot, so it fails as a transient timeout and frees it.
    public var generationTimeout: Duration
    public var shellTimeout: Duration
    public var approvalTimeout: Duration

    public init(
        deadline: Duration? = nil,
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
        self.deadline = deadline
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

    private enum CodingKeys: String, CodingKey {
        case deadline, maxTasks, maxGenerations, maxToolCalls, maxDepth, maxChildrenPerTask, maxRetriesPerTask
        case defaultToolTimeout, generationTimeout, shellTimeout, approvalTimeout
    }

    /// Budgets saved before `generationTimeout` existed decode with the default.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            deadline: try c.decodeIfPresent(Duration.self, forKey: .deadline),
            maxTasks: try c.decode(Int.self, forKey: .maxTasks),
            maxGenerations: try c.decodeIfPresent(Int.self, forKey: .maxGenerations),
            maxToolCalls: try c.decode(Int.self, forKey: .maxToolCalls),
            maxDepth: try c.decode(Int.self, forKey: .maxDepth),
            maxChildrenPerTask: try c.decode(Int.self, forKey: .maxChildrenPerTask),
            maxRetriesPerTask: try c.decode(Int.self, forKey: .maxRetriesPerTask),
            defaultToolTimeout: try c.decode(Duration.self, forKey: .defaultToolTimeout),
            generationTimeout: try c.decodeIfPresent(Duration.self, forKey: .generationTimeout) ?? .seconds(120),
            shellTimeout: try c.decode(Duration.self, forKey: .shellTimeout),
            approvalTimeout: try c.decode(Duration.self, forKey: .approvalTimeout)
        )
    }

    public static func profile(_ profile: ExecutionProfile) -> ExecutionBudget {
        switch profile {
        // Profiles differ in how much work a turn may fan out into; none limits generations or time.
        case .instant: ExecutionBudget(maxTasks: 8, maxToolCalls: 8)
        case .standard: ExecutionBudget(maxTasks: 32, maxToolCalls: 32)
        case .thorough: ExecutionBudget(maxTasks: 64, maxToolCalls: 96)
        }
    }

    /// Returns a budget no larger than either operand in every dimension.
    public func tightened(by other: ExecutionBudget) -> ExecutionBudget {
        ExecutionBudget(
            deadline: Self.tighter(deadline, other.deadline),
            maxTasks: min(maxTasks, other.maxTasks),
            maxGenerations: Self.tighter(maxGenerations, other.maxGenerations),
            maxToolCalls: min(maxToolCalls, other.maxToolCalls),
            maxDepth: min(maxDepth, other.maxDepth),
            maxChildrenPerTask: min(maxChildrenPerTask, other.maxChildrenPerTask),
            maxRetriesPerTask: min(maxRetriesPerTask, other.maxRetriesPerTask),
            defaultToolTimeout: min(defaultToolTimeout, other.defaultToolTimeout),
            generationTimeout: min(generationTimeout, other.generationTimeout),
            shellTimeout: min(shellTimeout, other.shellTimeout),
            approvalTimeout: min(approvalTimeout, other.approvalTimeout)
        )
    }
}

extension ExecutionBudget {
    /// The smaller of two optional limits, where nil means unlimited.
    static func tighter<Value: Comparable>(_ a: Value?, _ b: Value?) -> Value? {
        switch (a, b) {
        case let (a?, b?): min(a, b)
        case let (a?, nil): a
        case let (nil, b): b
        }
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
