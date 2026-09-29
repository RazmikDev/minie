import Foundation
import MinieCore

/// Explicit executable + argument invocation (`minie exec -- PROGRAM ARG...`, the agent's `run_command`). What it
/// may do comes from `CommandClassifier`: a read-only system program runs sandboxed and needs no approval inside the
/// workspace; anything else is privileged execution, approved with the reasons the classifier found (spec §15.3,
/// §19). The working directory does not confine what an unsandboxed process can read, write or send.
public struct ExecTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var program: String
        @Default public var arguments: [String]
        public var workingDirectory: String
        @Default public var environment: [String: String]
        /// Capture output for the caller only. By default stdout/stderr stream as events (the `minie exec`
        /// command); the agent sets this so command output reaches the model, not the screen.
        @Default public var quiet: Bool
        /// Seconds before the command is stopped; 0 takes the default for its kind (`CommandTimeouts`).
        @Default public var timeoutSeconds: Int

        public init(program: String, arguments: [String], workingDirectory: String, environment: [String: String] = [:], quiet: Bool = false, timeoutSeconds: Int = 0) {
            self.program = program
            self.arguments = arguments
            self.workingDirectory = workingDirectory
            self.environment = environment
            self.quiet = quiet
            self.timeoutSeconds = timeoutSeconds
        }
    }

    /// Programs that run scripts or other commands given as arguments. What they do cannot be read off the
    /// argument list, so their effects are unknown and they are approved once at a time (spec §15.3).
    public static let interpreters: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "python", "python3", "perl", "ruby", "node",
        "deno", "bun", "php", "lua", "osascript", "swift", "env", "xargs", "sudo", "su", "nohup", "time", "nice",
        "caffeinate", "script", "expect", "open", "awk", "gawk", "nawk", "xcrun", "arch", "exec", "watch",
    ]

    public static func isInterpreter(_ program: String) -> Bool {
        interpreters.contains((program as NSString).lastPathComponent)
    }

    public let descriptor = ToolDescriptor(
        name: "exec",
        purpose: "Run a program with an argument array.",
        capability: .shell,
        maximumRisk: .privileged,
        retrySafety: .requiresReconciliation,
        timeout: CommandTimeouts.privileged
    )

    public init() {}

    public func assess(_ arguments: Arguments) throws -> CommandAssessment {
        guard let executable = ProcessEnvironment.resolve(arguments.program, relativeTo: arguments.workingDirectory) else {
            throw TaskFailure(.invalidInput, "Program '\(arguments.program)' was not found or is not executable.")
        }
        return CommandClassifier.assess(executable: executable, arguments: arguments.arguments, workingDirectory: arguments.workingDirectory)
    }

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        try assess(arguments).effects
    }

    public func timeout(for arguments: Arguments) -> Duration? {
        CommandTimeouts.timeout(seconds: arguments.timeoutSeconds, readOnly: (try? assess(arguments))?.level == .readOnly)
    }

    /// Everything shown before approval: resolved executable, arguments, directory, environment overrides, timeout.
    public func describe(_ arguments: Arguments) -> String {
        let executable = ProcessEnvironment.resolve(arguments.program, relativeTo: arguments.workingDirectory) ?? arguments.program
        return CommandRun.describe(ShellQuoting.render([executable] + arguments.arguments), in: arguments.workingDirectory, environment: arguments.environment, timeout: timeout(for: arguments))
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<ProcessOutput> {
        guard let executable = ProcessEnvironment.resolve(arguments.program, relativeTo: arguments.workingDirectory) else {
            throw TaskFailure(.invalidInput, "Program '\(arguments.program)' was not found.")
        }
        let assessment = try assess(arguments)
        return try await CommandRun.run(
            ProcessSpec(
                executable: executable,
                arguments: arguments.arguments,
                workingDirectory: CanonicalPath.resolved(arguments.workingDirectory),
                environment: ProcessEnvironment.minimal(adding: arguments.environment),
                captureLimit: descriptor.outputLimit
            ),
            label: arguments.program,
            summary: describe(arguments),
            assessment: assessment,
            quiet: arguments.quiet,
            toolName: descriptor.name,
            context: context
        )
    }
}

/// A shell command line run by `/bin/sh -c` (`minie shell "LINE"`, the agent's `run_command` with one line). Shell
/// language is its own tool and its own approval (spec §15.3): the line runs exactly as written, never assembled
/// from pieces. A line of read-only programs with no file redirections runs sandboxed like `ExecTool`; shell
/// features whose effects cannot be read off the text make it unknown, approved once.
public struct ShellTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var line: String
        public var workingDirectory: String
        @Default public var environment: [String: String]
        @Default public var quiet: Bool
        @Default public var timeoutSeconds: Int

        public init(line: String, workingDirectory: String, environment: [String: String] = [:], quiet: Bool = false, timeoutSeconds: Int = 0) {
            self.line = line
            self.workingDirectory = workingDirectory
            self.environment = environment
            self.quiet = quiet
            self.timeoutSeconds = timeoutSeconds
        }
    }

    public static let shell = "/bin/sh"

    public let descriptor = ToolDescriptor(
        name: "shell",
        purpose: "Run a shell command line with /bin/sh.",
        capability: .shell,
        maximumRisk: .privileged,
        retrySafety: .requiresReconciliation,
        timeout: CommandTimeouts.privileged
    )

    public init() {}

    public func assess(_ arguments: Arguments) throws -> CommandAssessment {
        guard !arguments.line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TaskFailure(.invalidInput, "The shell command line is empty.")
        }
        return CommandClassifier.assess(shellLine: arguments.line, workingDirectory: arguments.workingDirectory)
    }

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        try assess(arguments).effects
    }

    public func timeout(for arguments: Arguments) -> Duration? {
        CommandTimeouts.timeout(seconds: arguments.timeoutSeconds, readOnly: (try? assess(arguments))?.level == .readOnly)
    }

    public func describe(_ arguments: Arguments) -> String {
        CommandRun.describe("sh -c \(ShellQuoting.quote(arguments.line))", in: arguments.workingDirectory, environment: arguments.environment, timeout: timeout(for: arguments))
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<ProcessOutput> {
        try await CommandRun.run(
            ProcessSpec(
                executable: Self.shell,
                arguments: ["-c", arguments.line],
                workingDirectory: CanonicalPath.resolved(arguments.workingDirectory),
                environment: ProcessEnvironment.minimal(adding: arguments.environment),
                captureLimit: descriptor.outputLimit
            ),
            label: "sh",
            summary: describe(arguments),
            assessment: try assess(arguments),
            quiet: arguments.quiet,
            toolName: descriptor.name,
            context: context
        )
    }
}

/// How long a command may run: read-only commands two minutes, others ten (builds and test runs take a while;
/// Ctrl-C always stops them). An explicit number of seconds overrides both.
public enum CommandTimeouts {
    public static let readOnly: Duration = .seconds(120)
    public static let privileged: Duration = .seconds(600)

    static func timeout(seconds: Int, readOnly: Bool) -> Duration {
        seconds > 0 ? .seconds(seconds) : (readOnly ? Self.readOnly : privileged)
    }

    static func text(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        return seconds % 60 == 0 ? "\(seconds / 60) min" : "\(seconds) s"
    }
}

/// What `ExecTool` and `ShellTool` share: the approval text and the run itself.
enum CommandRun {
    static func describe(_ command: String, in directory: String, environment: [String: String], timeout: Duration?) -> String {
        var parts = [command, "in \(CanonicalPath.resolved(directory))"]
        if !environment.isEmpty {
            parts.append("env " + environment.keys.sorted().map { "\($0)=…" }.joined(separator: " "))
        }
        if let timeout { parts.append("(timeout \(CommandTimeouts.text(timeout)))") }
        return parts.joined(separator: " ")
    }

    /// Runs `spec`. A command authorized without privileged execution always runs inside the sandbox, whatever
    /// the assessment says now: the approval, not a second look, decides how much it may do.
    static func run(
        _ spec: ProcessSpec,
        label: String,
        summary: String,
        assessment: CommandAssessment,
        quiet: Bool,
        toolName: String,
        context: ToolExecutionContext
    ) async throws -> ToolOutcome<ProcessOutput> {
        let sandboxed = !context.effects.effects.contains(.privilegedExecution)
        let program = spec.executable
        var spec = spec
        if sandboxed {
            guard CommandSandbox.isAvailable else {
                throw TaskFailure(.toolUnavailable, "The read-only sandbox (sandbox-exec) is not available.")
            }
            spec.environment.merge(assessment.environment) { _, new in new }
            spec = CommandSandbox.wrap(spec)
        }
        let silent: @Sendable (ProcessStream, String) async -> Void = { _, _ in }
        let output = try await ProcessRunner.run(spec, onOutput: quiet ? silent : context.emitOutput)
        var warnings: [TaskWarning] = []
        if output.stdoutTruncated || output.stderrTruncated {
            warnings.append(.truncated("Output beyond \(spec.captureLimit) bytes per stream was discarded and cannot be recovered."))
        }
        if output.lingeringDescendants {
            warnings.append(TaskWarning("lingeringProcesses", "Processes started by \(label) were still running after it exited."))
        }
        let status = output.exitStatus.map(String.init) ?? "signal \(output.terminatingSignal ?? 0)"
        // A sandboxed command cannot have changed anything; an unsandboxed one's side effects cannot be determined.
        let effects = sandboxed ? [] : [EffectRecord(
            summary: "Ran \(summary) (exit \(status))",
            effects: context.effects.effects.union(.privilegedExecution),
            outcome: .unknown,
            taskID: context.taskID,
            toolName: toolName,
            paths: [spec.workingDirectory]
        )]
        return ToolOutcome(
            output,
            sources: [SourceReference(kind: .tool, identity: program, retrievedAt: Date())],
            effects: effects,
            warnings: warnings
        )
    }
}

/// Renders argument arrays the way a shell user would type them, for approval prompts and reports only. Minie
/// never passes these strings to a shell.
public enum ShellQuoting {
    public static func quote(_ argument: String) -> String {
        argument.isEmpty || argument.contains(where: { " \t\n\"'$\\|&;<>()*?[]{}`#~!".contains($0) }) ? "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'" : argument
    }

    public static func render(_ command: [String]) -> String {
        command.map(quote).joined(separator: " ")
    }
}
