import Foundation
import MinieCore
import MinieTools

/// `minie git status`: the repository's branch and changed files, without the model.
public struct GitStatusHandler: TaskHandler {
    public struct Input: Codable, Sendable {
        /// Defaults to the session's working directory.
        public var directory: String?
        public init(directory: String? = nil) { self.directory = directory }
    }

    public let kind = WorkflowKind.gitStatus
    public let retrySafety = RetrySafety.readOnly

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let directory = (try? context.task.input.decode(Input.self))?.directory ?? context.workingDirectory
        let outcome = try await context.invoke(GitTool(), .init(.status, directory: directory))
        guard let status = outcome.value.status else { throw TaskFailure(.toolExecutionFailed, "Could not parse git status.") }
        return TaskResult(status: .completed, value: .text(status.summary(repository: outcome.value.repository)), sources: outcome.sources)
    }
}

/// `minie review`: staged and unstaged tracked changes reviewed separately; untracked files are listed, not read.
public struct ReviewHandler: TaskHandler {
    public let kind = WorkflowKind.review
    public let retrySafety = RetrySafety.readOnly

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let directory = context.workingDirectory
        await context.progress("Inspecting repository", kind: .tool)
        let status = try await context.invoke(GitTool(), .init(.status, directory: directory))
        let staged = try await context.invoke(GitTool(), .init(.diffStaged, directory: directory))
        let unstaged = try await context.invoke(GitTool(), .init(.diffUnstaged, directory: directory))

        var specs: [TaskSpec] = []
        for (key, title, diff) in [("staged", "Review staged changes", staged.value), ("unstaged", "Review unstaged changes", unstaged.value)]
        where !diff.text.isEmpty {
            specs.append(TaskSpec(key: key, kind: WorkflowKind.reviewDiff, title: title, input: try JSONValue.encode(ReviewDiffHandler.Input(label: key, diff: diff.text))))
        }
        let untracked = status.value.status?.untracked ?? []
        guard !specs.isEmpty else {
            let note = untracked.isEmpty ? "" : "\n\(untracked.count) untracked file(s) were not reviewed: \(untracked.prefix(10).joined(separator: ", "))"
            return TaskResult(status: .completed, value: .text("No tracked changes to review.\(note)"), sources: status.sources)
        }
        await context.progress("Reviewing \(specs.map(\.key).joined(separator: " and ")) changes")
        let results = try await context.runChildren(specs)

        var sections: [String] = []
        var warnings = staged.warnings + unstaged.warnings
        var complete = !staged.value.truncated && !unstaged.value.truncated
        for spec in specs {
            if let result = results[spec.key], result.status == .completed, let text = result.value?.text {
                sections.append("## \(spec.key.capitalized) changes\n\(text)")
                warnings += result.warnings
            } else {
                complete = false
                warnings.append(.missingInput("The \(spec.key) diff could not be reviewed."))
            }
        }
        if !untracked.isEmpty {
            sections.append("## Untracked files (not read)\n" + untracked.prefix(20).map { "- \($0)" }.joined(separator: "\n"))
        }
        guard !sections.isEmpty else { throw TaskFailure(.dependencyFailed, "No diff could be reviewed.") }
        return TaskResult(
            status: complete ? .completed : .partial,
            value: .text(sections.joined(separator: "\n\n")),
            warnings: warnings,
            sources: status.sources + staged.sources + unstaged.sources
        )
    }
}

/// One diff reviewed by the model, bounded to half the context window.
public struct ReviewDiffHandler: TaskHandler {
    public struct Input: Codable, Sendable {
        public var label: String
        public var diff: String
        public init(label: String, diff: String) {
            self.label = label
            self.diff = diff
        }
    }

    public let kind = WorkflowKind.reviewDiff
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let input = try context.task.input.decode(Input.self)
        let maxBytes = TokenEstimate.bytes(forTokens: await context.contextSize() / 2)
        var diff = input.diff
        var warnings: [TaskWarning] = []
        if diff.utf8.count > maxBytes {
            diff = diff.prefixBytes(maxBytes)
            warnings.append(.truncated("The \(input.label) diff was too large; only its first \(maxBytes / 1024) KB were reviewed."))
        }
        let text = try await context.generateText(Prompts.withConstants(Prompts.review(diff, label: input.label), context.constants))
        return TaskResult(status: warnings.isEmpty ? .completed : .partial, value: .text(text), warnings: warnings)
    }
}
