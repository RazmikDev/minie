import Foundation

/// Executes one kind of task. Handlers run outside dispatcher isolation and reach capabilities only via `TaskContext`.
public protocol TaskHandler: Sendable {
    var kind: TaskKind { get }
    /// Whether a transient failure of this task may be retried.
    var retrySafety: RetrySafety { get }
    func run(_ context: TaskContext) async throws -> TaskResult
}

/// Everything a dispatcher needs from its host process.
public struct RuntimeEnvironment: Sendable {
    public var handlers: [TaskKind: any TaskHandler]
    public var model: (any ModelClient)?
    public var clock: any MonotonicClock
    public var prompter: (any PermissionPrompter)?
    public var limits: ConcurrencyLimits
    /// Facts fixed at process start (start time, working folder, …), available to every task.
    public var constants: RuntimeConstants

    public init(
        handlers: [any TaskHandler],
        model: (any ModelClient)? = nil,
        clock: any MonotonicClock = SystemClock(),
        prompter: (any PermissionPrompter)? = nil,
        limits: ConcurrencyLimits = .default,
        constants: RuntimeConstants = .capture(interface: .test, version: "dev")
    ) {
        self.handlers = Dictionary(handlers.map { ($0.kind, $0) }, uniquingKeysWith: { _, last in last })
        self.model = model
        self.clock = clock
        self.prompter = prompter
        self.limits = limits
        self.constants = constants
    }
}
