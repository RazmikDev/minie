import Foundation
import MinieCore

/// Explicit executable + argument invocation (`minie exec -- PROGRAM ARG...`). Privileged execution: the
/// working directory does not confine what the process can read, write or send (spec §15.3, §19).
public struct ExecTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var program: String
        @Default public var arguments: [String]
        public var workingDirectory: String
        @Default public var environment: [String: String]
        /// Capture output for the caller only. By default stdout/stderr stream as events (the `minie exec`
        /// command); the agent sets this so command output reaches the model, not the screen.
        @Default public var quiet: Bool

        public init(program: String, arguments: [String], workingDirectory: String, environment: [String: String] = [:], quiet: Bool = false) {
            self.program = program
            self.arguments = arguments
            self.workingDirectory = workingDirectory
            self.environment = environment
            self.quiet = quiet
        }
    }

    /// Programs that run scripts or other commands given as arguments. What they do cannot be read off the
    /// argument list, so their effects are unknown and they are approved once at a time (spec §15.3).
    public static let interpreters: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "python", "python3", "perl", "ruby", "node",
        "deno", "bun", "php", "lua", "osascript", "swift", "env", "xargs", "sudo", "su", "nohup", "time", "nice",
        "caffeinate", "script", "expect", "open",
    ]

    public static func isInterpreter(_ program: String) -> Bool {
        interpreters.contains((program as NSString).lastPathComponent)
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
        let directory = CanonicalPath.resolved(arguments.workingDirectory)
        if Self.isInterpreter(arguments.program) {
            return .unknown(paths: [directory])
        }
        return ToolEffects(effects: .privilegedExecution, paths: [directory])
    }

    /// Everything shown before approval: resolved executable, arguments, directory, environment overrides.
    public func describe(_ arguments: Arguments) -> String {
        let executable = ProcessEnvironment.resolve(arguments.program) ?? arguments.program
        var parts = [ShellQuoting.render([executable] + arguments.arguments)]
        parts.append("in \(CanonicalPath.resolved(arguments.workingDirectory))")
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
            workingDirectory: CanonicalPath.resolved(arguments.workingDirectory),
            environment: ProcessEnvironment.minimal(adding: arguments.environment),
            captureLimit: descriptor.outputLimit
        )
        let silent: @Sendable (ProcessStream, String) async -> Void = { _, _ in }
        let output = try await ProcessRunner.run(spec, onOutput: arguments.quiet ? silent : context.emitOutput)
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
}

/// Renders argument arrays the way a shell user would type them, for approval prompts and reports only. Minie
/// never passes these strings to a shell.
public enum ShellQuoting {
    public static func quote(_ argument: String) -> String {
        argument.isEmpty || argument.contains(where: { " \t\"'$\\".contains($0) }) ? "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'" : argument
    }

    public static func render(_ command: [String]) -> String {
        command.map(quote).joined(separator: " ")
    }
}
