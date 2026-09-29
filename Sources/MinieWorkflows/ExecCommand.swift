import Foundation
import MinieCore
import MinieTools

/// The machine-readable result of `minie exec`: how the child ended and how much it printed. The output itself
/// streams live as events.
public struct ExecSummary: Codable, Sendable, Hashable {
    public var exitStatus: Int32?
    public var signal: Int32?
    public var stdoutBytes: Int
    public var stderrBytes: Int

    public init(_ output: ProcessOutput) {
        exitStatus = output.exitStatus
        signal = output.terminatingSignal
        stdoutBytes = output.stdoutBytes
        stderrBytes = output.stderrBytes
    }
}

/// `minie exec -- PROGRAM ARG...`: one program run; a nonzero child exit is a failure carrying the status.
public struct ExecHandler: TaskHandler {
    public let kind = WorkflowKind.exec
    public let retrySafety = RetrySafety.requiresReconciliation

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let arguments = try context.task.input.decode(ExecTool.Arguments.self)
        return try Self.result(try await context.invoke(ExecTool(), arguments), label: arguments.program)
    }

    /// The summary as the value; a nonzero exit or a signal fails the task with the child's status.
    static func result(_ outcome: ToolOutcome<ProcessOutput>, label: String) throws -> TaskResult {
        let output = outcome.value
        let value = ResultValue.structured(try JSONValue.encode(ExecSummary(output)))
        guard output.succeeded else {
            let code = output.exitStatus.map { "exit status \($0)" } ?? "signal \(output.terminatingSignal ?? 0)"
            return TaskResult(
                status: .failed,
                value: value,
                warnings: outcome.warnings,
                failures: [TaskFailure(.toolExecutionFailed, "\(label) finished with \(code).", details: ["childExitStatus": output.exitStatus.map(String.init) ?? ""])],
                sources: outcome.sources,
                effects: outcome.effects
            )
        }
        return TaskResult(status: .completed, value: value, warnings: outcome.warnings, sources: outcome.sources, effects: outcome.effects)
    }
}

/// `minie shell "LINE"`: one shell command line, run by /bin/sh exactly as written.
public struct ShellHandler: TaskHandler {
    public let kind = WorkflowKind.shell
    public let retrySafety = RetrySafety.requiresReconciliation

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let arguments = try context.task.input.decode(ShellTool.Arguments.self)
        return try ExecHandler.result(try await context.invoke(ShellTool(), arguments), label: "The command")
    }
}
