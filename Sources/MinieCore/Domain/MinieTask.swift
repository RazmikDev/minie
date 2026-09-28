import Foundation

/// Identifies which handler executes a task.
public struct TaskKind: Hashable, Sendable, Codable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }
}

public enum TaskPriority: Int, Hashable, Sendable, Codable, Comparable {
    case background = 0
    case interactive = 1

    public static func < (lhs: TaskPriority, rhs: TaskPriority) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct TaskDependency: Hashable, Sendable, Codable {
    public var taskID: TaskID
    public var isRequired: Bool
    /// When required, whether a `partial` result satisfies the consumer's input contract.
    public var acceptsPartial: Bool

    public init(_ taskID: TaskID, isRequired: Bool = true, acceptsPartial: Bool = false) {
        self.taskID = taskID
        self.isRequired = isRequired
        self.acceptsPartial = acceptsPartial
    }

    public static func required(_ id: TaskID, acceptsPartial: Bool = false) -> TaskDependency {
        TaskDependency(id, isRequired: true, acceptsPartial: acceptsPartial)
    }

    public static func optional(_ id: TaskID) -> TaskDependency {
        TaskDependency(id, isRequired: false)
    }
}

/// Task lifecycle state (spec §11). `finished` is terminal and immutable.
public enum TaskState: Hashable, Sendable, Codable {
    case pending
    case running
    case waitingForPermission(PermissionRequestID)
    case waitingForChildren
    case finished(TaskResult)

    public var isTerminal: Bool {
        if case .finished = self { return true }
        return false
    }

    public var isWaiting: Bool {
        switch self {
        case .waitingForPermission, .waitingForChildren: true
        default: false
        }
    }

    public var label: String {
        switch self {
        case .pending: "pending"
        case .running: "running"
        case .waitingForPermission: "waitingForPermission"
        case .waitingForChildren: "waitingForChildren"
        case .finished(let result): result.status.rawValue
        }
    }

    /// Legal transitions (spec §11.1).
    public func canTransition(to next: TaskState) -> Bool {
        switch (self, next) {
        case (.finished, _): false
        case (_, .finished): true
        case (.pending, .running): true
        // A retry returns the task to pending for rescheduling.
        case (.running, .pending): true
        case (.running, .waitingForPermission), (.running, .waitingForChildren): true
        case (.waitingForPermission, .pending), (.waitingForChildren, .pending): true
        // Resuming directly to running is allowed when the resource is still held by the scheduler.
        case (.waitingForPermission, .running), (.waitingForChildren, .running): true
        default: false
        }
    }
}

/// One dispatcher-managed bounded unit of work. Not a Swift concurrency `Task`.
public struct MinieTask: Hashable, Sendable, Codable {
    public let id: TaskID
    public let parentID: TaskID?
    public let depth: Int
    public let kind: TaskKind
    public let title: String
    public let input: JSONValue
    public let dependencies: [TaskDependency]
    public let budget: TaskBudget
    public let priority: TaskPriority
    public internal(set) var state: TaskState
    public internal(set) var attempt: Int

    public init(
        id: TaskID = TaskID(),
        parentID: TaskID?,
        depth: Int,
        kind: TaskKind,
        title: String,
        input: JSONValue = .null,
        dependencies: [TaskDependency] = [],
        budget: TaskBudget = .unlimited,
        priority: TaskPriority = .interactive
    ) {
        self.id = id
        self.parentID = parentID
        self.depth = depth
        self.kind = kind
        self.title = title
        self.input = input
        self.dependencies = dependencies
        self.budget = budget
        self.priority = priority
        self.state = .pending
        self.attempt = 0
    }

    public var result: TaskResult? {
        if case .finished(let result) = state { return result }
        return nil
    }
}

/// A child proposed by a task or planner, before admission.
public struct TaskSpec: Hashable, Sendable {
    /// Plan-local key used to express sibling dependencies. Must be unique within the group.
    public var key: String
    public var kind: TaskKind
    public var title: String
    public var input: JSONValue
    /// Keys of siblings this task depends on.
    public var dependsOn: [String]
    /// Keys of dependencies that are optional; others are required.
    public var optionalDependencies: Set<String>
    public var acceptsPartialFrom: Set<String>
    public var budget: TaskBudget
    public var priority: TaskPriority

    public init(
        key: String,
        kind: TaskKind,
        title: String,
        input: JSONValue = .null,
        dependsOn: [String] = [],
        optionalDependencies: Set<String> = [],
        acceptsPartialFrom: Set<String> = [],
        budget: TaskBudget = .unlimited,
        priority: TaskPriority = .interactive
    ) {
        self.key = key
        self.kind = kind
        self.title = title
        self.input = input
        self.dependsOn = dependsOn
        self.optionalDependencies = optionalDependencies
        self.acceptsPartialFrom = acceptsPartialFrom
        self.budget = budget
        self.priority = priority
    }
}
