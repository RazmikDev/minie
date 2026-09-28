import Foundation
import MinieCore

/// Explicit executable + argument invocation (`minie exec -- PROGRAM ARG...`). Privileged execution: the
/// working directory does not confine what the process can read, write or send (spec §15.3, §19).
public struct ExecTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var program: String
        public var arguments: [String]
        public var workingDirectory: String
        public var environment: [String: String]

        public init(program: String, arguments: [String], workingDirectory: String, environment: [String: String] = [:]) {
            self.program = program
            self.arguments = arguments
            self.workingDirectory = workingDirectory
            self.environment = environment
        }
    }

    public let descriptor = ToolDescriptor(
        name: "exec",
        purpose: "Run an explicitly requested program with an argument array.",
        capability: .shell,
        maximumRisk: .privileged,
        retrySafety: .requiresReconciliation,
        timeout: .seconds(60)
    )

    public init() {}

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        guard ProcessEnvironment.resolve(arguments.program) != nil else {
            throw TaskFailure(.invalidInput, "Program '\(arguments.program)' was not found or is not executable.")
        }
        return ToolEffects(effects: .privilegedExecution, paths: [FileSystemPaths.canonical(arguments.workingDirectory)])
    }

    /// Everything shown before approval: resolved executable, arguments, directory, environment overrides.
    public func describe(_ arguments: Arguments) -> String {
        let executable = ProcessEnvironment.resolve(arguments.program) ?? arguments.program
        var parts = [([executable] + arguments.arguments).map(Self.quote).joined(separator: " ")]
        parts.append("in \(FileSystemPaths.canonical(arguments.workingDirectory))")
        if !arguments.environment.isEmpty {
            parts.append("env " + arguments.environment.keys.sorted().map { "\($0)=…" }.joined(separator: " "))
        }
        return parts.joined(separator: " ")
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<ProcessOutput> {
        guard let executable = ProcessEnvironment.resolve(arguments.program) else {
            throw TaskFailure(.invalidInput, "Program '\(arguments.program)' was not found.")
        }
        let spec = ProcessSpec(
            executable: executable,
            arguments: arguments.arguments,
            workingDirectory: FileSystemPaths.canonical(arguments.workingDirectory),
            environment: ProcessEnvironment.minimal(adding: arguments.environment),
            captureLimit: descriptor.outputLimit
        )
        let output = try await ProcessRunner.run(spec, onOutput: context.emitOutput)
        var warnings: [TaskWarning] = []
        if output.stdoutTruncated || output.stderrTruncated {
            warnings.append(.truncated("Output beyond \(descriptor.outputLimit) bytes per stream was discarded and cannot be recovered."))
        }
        if output.lingeringDescendants {
            warnings.append(TaskWarning("lingeringProcesses", "Processes started by \(arguments.program) were still running after it exited."))
        }
        return ToolOutcome(
            output,
            sources: [SourceReference(kind: .tool, identity: executable, retrievedAt: Date())],
            effects: [EffectRecord(
                summary: "Ran \(describe(arguments)) (exit \(output.exitStatus.map(String.init) ?? "signal \(output.terminatingSignal ?? 0)"))",
                effects: .privilegedExecution,
                // An arbitrary program's side effects cannot be determined.
                outcome: .unknown,
                taskID: context.taskID,
                toolName: descriptor.name,
                paths: [spec.workingDirectory]
            )],
            warnings: warnings
        )
    }

    static func quote(_ argument: String) -> String {
        argument.isEmpty || argument.contains(where: { " \t\"'$\\".contains($0) }) ? "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'" : argument
    }
}
