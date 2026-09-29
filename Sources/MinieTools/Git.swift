import Foundation
import MinieCore

/// Read-only Git inspection through the installed executable, with configuration-triggered execution disabled
/// (pager, external diff, textconv, hooks, fsmonitor, credential helpers; spec §15.4).
public struct GitTool: MinieTool {
    public enum Operation: String, Codable, Sendable {
        case status, diffUnstaged, diffStaged, log, showHead
    }

    public struct Arguments: Codable, Sendable {
        public var operation: Operation
        public var directory: String
        public var limit: Int

        public init(_ operation: Operation, directory: String, limit: Int = 20) {
            self.operation = operation
            self.directory = directory
            self.limit = limit
        }
    }

    public struct Output: Codable, Sendable {
        public var repository: String
        public var head: String?
        public var text: String
        public var status: GitStatus?
        public var truncated: Bool
    }

    public let descriptor = ToolDescriptor(
        name: "git",
        purpose: "Inspect a Git repository without modifying it.",
        capability: .git,
        maximumRisk: .readOnly,
        retrySafety: .readOnly,
        timeout: .seconds(30)
    )

    let executable: String?

    public init(executable: String? = ProcessEnvironment.resolve("git")) {
        self.executable = executable
    }

    public func availability() async -> CapabilityState {
        executable == nil ? .unavailable(reason: "git was not found on PATH") : .available
    }

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        ToolEffects(effects: .localRead, paths: [CanonicalPath.resolved(arguments.directory)])
    }

    public func describe(_ arguments: Arguments) -> String {
        "\(arguments.operation.rawValue) in \(CanonicalPath.resolved(arguments.directory))"
    }

    /// Flags that neutralize configuration-triggered execution for inspection commands.
    static let hardening = [
        "--no-pager",
        "-c", "core.pager=cat",
        "-c", "core.fsmonitor=false",
        "-c", "core.hooksPath=/dev/null",
        "-c", "diff.external=",
        "-c", "credential.helper=",
        "-c", "protocol.allow=never",
        "-c", "color.ui=false",
    ]

    /// `hardening` as environment variables, for Git run as a command (`minie exec`, `run_command`): the user's
    /// arguments stay as typed, and the same configuration-triggered programs stay off.
    static let configEnvironment: [String: String] = {
        let settings = [
            ("core.pager", "cat"), ("core.fsmonitor", "false"), ("core.hooksPath", "/dev/null"), ("diff.external", ""),
            ("credential.helper", ""), ("protocol.allow", "never"),
        ]
        var environment = ["GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0", "GIT_PAGER": "cat", "GIT_CONFIG_COUNT": String(settings.count)]
        for (index, (key, value)) in settings.enumerated() {
            environment["GIT_CONFIG_KEY_\(index)"] = key
            environment["GIT_CONFIG_VALUE_\(index)"] = value
        }
        return environment
    }()

    static let environment: [String: String] = [
        "GIT_TERMINAL_PROMPT": "0",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_OPTIONAL_LOCKS": "0",
        "GIT_PAGER": "cat",
        "LC_ALL": "C",
    ]

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        guard let executable else { throw TaskFailure(.toolUnavailable, "git was not found on PATH") }
        let directory = CanonicalPath.resolved(arguments.directory)
        let root = try await git(executable, ["rev-parse", "--show-toplevel"], in: directory)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let head = try? await git(executable, ["rev-parse", "--verify", "HEAD"], in: root).trimmingCharacters(in: .whitespacesAndNewlines)

        let command: [String] = switch arguments.operation {
        case .status: ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal"]
        case .diffUnstaged: ["diff", "--no-ext-diff", "--no-textconv", "--stat", "--patch"]
        case .diffStaged: ["diff", "--cached", "--no-ext-diff", "--no-textconv", "--stat", "--patch"]
        case .log: ["log", "-n", "\(max(1, arguments.limit))", "--format=%H%x09%an%x09%ad%x09%s", "--date=short"]
        case .showHead: ["show", "--no-ext-diff", "--no-textconv", "--stat", "--format=%H%n%an%n%s", "HEAD"]
        }
        let output = try await run(executable, command, in: root, limit: 256 << 10)
        let status = arguments.operation == .status ? GitStatus.parse(porcelainV2: output.stdout) : nil
        let revision = head ?? "unborn"
        return ToolOutcome(
            Output(repository: root, head: head, text: output.stdout, status: status, truncated: output.stdoutTruncated),
            sources: [SourceReference(kind: .git, identity: root, locator: arguments.operation.rawValue, retrievedAt: Date(), revision: revision)],
            truncation: output.stdoutTruncated ? Truncation(originalSize: output.stdoutBytes, retainedRange: 1 ... output.stdout.utf8.count, continuation: nil) : nil,
            warnings: output.stdoutTruncated ? [.truncated("Git output was truncated to \(output.stdout.utf8.count) of \(output.stdoutBytes) bytes.")] : []
        )
    }

    private func git(_ executable: String, _ arguments: [String], in directory: String) async throws -> String {
        try await run(executable, arguments, in: directory, limit: 64 << 10).stdout
    }

    private func run(_ executable: String, _ arguments: [String], in directory: String, limit: Int) async throws -> ProcessOutput {
        let spec = ProcessSpec(
            executable: executable,
            arguments: Self.hardening + arguments,
            workingDirectory: directory,
            environment: ProcessEnvironment.minimal(adding: Self.environment),
            captureLimit: limit
        )
        let output = try await ProcessRunner.run(spec)
        guard output.succeeded else {
            let message = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if message.contains("not a git repository") {
                throw TaskFailure(.invalidInput, "\(directory) is not inside a Git repository.")
            }
            throw TaskFailure(.toolExecutionFailed, "git \(arguments.first ?? "") failed: \(message.prefix(300))")
        }
        return output
    }
}

/// Parsed `git status --porcelain=v2 --branch -z`.
public struct GitStatus: Codable, Sendable, Hashable {
    public struct Entry: Codable, Sendable, Hashable {
        public var path: String
        /// Index (staged) state letter, "." if unchanged.
        public var staged: String
        /// Worktree (unstaged) state letter, "." if unchanged.
        public var unstaged: String
    }

    public var branch: String?
    public var upstream: String?
    public var ahead: Int
    public var behind: Int
    public var entries: [Entry]
    public var untracked: [String]
    public var conflicted: [String]

    public var staged: [Entry] { entries.filter { $0.staged != "." } }
    public var unstaged: [Entry] { entries.filter { $0.unstaged != "." } }
    public var isClean: Bool { staged.isEmpty && unstaged.isEmpty && untracked.isEmpty && conflicted.isEmpty }

    /// Compact text for the user and the model: branch, tracking, then each group of paths. Untracked files are
    /// named but never read.
    public func summary(repository: String) -> String {
        var lines = ["\((repository as NSString).lastPathComponent) on \(branch ?? "detached HEAD")"
            + (upstream.map { " ↔ \($0) (+\(ahead)/-\(behind))" } ?? "")]
        if isClean { lines.append("clean") }
        if !staged.isEmpty {
            lines.append("staged:")
            lines += staged.map { "  \($0.staged) \($0.path)" }
        }
        if !unstaged.isEmpty {
            lines.append("unstaged:")
            lines += unstaged.map { "  \($0.unstaged) \($0.path)" }
        }
        if !conflicted.isEmpty {
            lines.append("conflicted:")
            lines += conflicted.map { "  \($0)" }
        }
        if !untracked.isEmpty {
            lines.append("untracked (not read):")
            lines += untracked.prefix(50).map { "  \($0)" }
            if untracked.count > 50 { lines.append("  … \(untracked.count - 50) more") }
        }
        return lines.joined(separator: "\n")
    }

    static func parse(porcelainV2 text: String) -> GitStatus {
        var status = GitStatus(branch: nil, upstream: nil, ahead: 0, behind: 0, entries: [], untracked: [], conflicted: [])
        var records = text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[...]
        while let record = records.popFirst() {
            if record.hasPrefix("# branch.head ") {
                let name = String(record.dropFirst("# branch.head ".count))
                status.branch = name == "(detached)" ? nil : name
            } else if record.hasPrefix("# branch.upstream ") {
                status.upstream = String(record.dropFirst("# branch.upstream ".count))
            } else if record.hasPrefix("# branch.ab ") {
                for part in record.dropFirst("# branch.ab ".count).split(separator: " ") {
                    if part.hasPrefix("+") { status.ahead = Int(part.dropFirst()) ?? 0 }
                    if part.hasPrefix("-") { status.behind = Int(part.dropFirst()) ?? 0 }
                }
            } else if record.hasPrefix("1 ") {
                let fields = record.split(separator: " ", maxSplits: 8)
                if fields.count == 9 { status.entries.append(entry(xy: fields[1], path: String(fields[8]))) }
            } else if record.hasPrefix("2 ") {
                // Rename/copy: the original path follows as the next NUL-separated record.
                let fields = record.split(separator: " ", maxSplits: 9)
                if fields.count == 10 { status.entries.append(entry(xy: fields[1], path: String(fields[9]))) }
                _ = records.popFirst()
            } else if record.hasPrefix("u ") {
                let fields = record.split(separator: " ", maxSplits: 10)
                if let path = fields.last { status.conflicted.append(String(path)) }
            } else if record.hasPrefix("? ") {
                status.untracked.append(String(record.dropFirst(2)))
            }
        }
        return status
    }

    private static func entry(xy: Substring, path: String) -> Entry {
        let letters = Array(xy)
        return Entry(path: path, staged: String(letters.first ?? "."), unstaged: String(letters.dropFirst().first ?? "."))
    }
}
