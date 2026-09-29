import Foundation

/// Identifies which handler executes a task.
public struct TaskKind: Hashable, Sendable, Codable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }
}

/// Task lifecycle state (spec §11). `finished` is terminal and immutable. A task is running while it waits for its
/// children or for an approval.
public enum TaskState: Hashable, Sendable, Codable {
    case pending
    case running
    case finished(TaskResult)

    public var isTerminal: Bool {
        if case .finished = self { return true }
        return false
    }

    public var label: String {
        switch self {
        case .pending: "pending"
        case .running: "running"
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
    public internal(set) var state: TaskState
    public internal(set) var attempt: Int

    public init(id: TaskID = TaskID(), parentID: TaskID?, depth: Int, kind: TaskKind, title: String, input: JSONValue = .null) {
        self.id = id
        self.parentID = parentID
        self.depth = depth
        self.kind = kind
        self.title = title
        self.input = input
        self.state = .pending
        self.attempt = 0
    }

    public var result: TaskResult? {
        if case .finished(let result) = state { return result }
        return nil
    }
}

/// A child a task starts, before admission.
public struct TaskSpec: Hashable, Sendable {
    /// The key its result comes back under; unique within the group.
    public var key: String
    public var kind: TaskKind
    public var title: String
    public var input: JSONValue

    public init(key: String, kind: TaskKind, title: String, input: JSONValue = .null) {
        self.key = key
        self.kind = kind
        self.title = title
        self.input = input
    }
}
