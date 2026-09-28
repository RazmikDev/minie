import Foundation
import MinieCore
import MinieTools

extension WorkflowKind {
    /// Worker agent: runs a `WorkRequest`, returns a `WorkReport`.
    public static let worker: TaskKind = "worker"
    /// Extraction subagent: condenses one large output into facts (`ExtractRequest` → `Extract`).
    public static let extract: TaskKind = "worker.extract"
}

/// The worker (dispatch) agent as a dispatcher task: its own context, fed only by the `WorkRequest`.
public struct WorkerHandler: TaskHandler {
    public let kind = WorkflowKind.worker
    public let retrySafety = RetrySafety.requiresReconciliation

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let request = try context.task.input.decode(WorkRequest.self)
        let outcome = try await Agent.work(context, request: request)
        let status: CompletionStatus = switch outcome.report.status {
        case .done, .notApplicable: .completed
        case .partial, .failed: .partial
        }
        return TaskResult(status: status, value: .structured(try JSONValue.encode(outcome.report)), warnings: outcome.warnings, sources: outcome.sources)
    }
}

/// Extraction subagent. Text that fits its window is condensed by one guided generation; larger text is split
/// into chunks handled by child extractors (recursively, within depth and budget), whose facts are merged.
public struct ExtractHandler: TaskHandler {
    public let kind = WorkflowKind.extract
    public let retrySafety = RetrySafety.idempotent

    static let maxChunks = 4
    static let maxMergedFacts = 12

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let request = try context.task.input.decode(ExtractRequest.self)
        let contextTokens = await context.model?.contextSize() ?? 4096
        let capacity = TokenEstimate.bytes(forTokens: contextTokens / 2)

        if request.text.utf8.count > capacity, await canRecurse(context, chunks: Self.maxChunks) {
            return try await splitAndMerge(request, capacity: capacity, context: context)
        }
        var bounded = request
        var warnings: [TaskWarning] = []
        if request.text.utf8.count > capacity {
            bounded.text = String(decoding: Array(request.text.utf8.prefix(capacity)), as: UTF8.self)
            warnings.append(.truncated("Only the first \(capacity / 1024) KB of \(request.label) were condensed."))
        }
        let value = try await context.generateStructured(Prompts.extract(bounded), schema: Extract.schema)
        let extract = Extract.parse(value, source: request.source)
        return TaskResult(status: .completed, value: .structured(try JSONValue.encode(extract)), warnings: warnings)
    }

    /// Child extractors fit if the tree has depth left and the session can pay for each chunk plus the reply.
    func canRecurse(_ context: TaskContext, chunks: Int) async -> Bool {
        guard context.task.depth + 1 <= context.policy.budget.maxDepth else { return false }
        let left = await context.remainingBudget()
        return left.generations - chunks >= 2 && left.tasks >= chunks
    }

    func splitAndMerge(_ request: ExtractRequest, capacity: Int, context: TaskContext) async throws -> TaskResult {
        let chunks = Chunker.split(request.text, maxBytes: capacity, firstLine: 1)
        let used = Array(chunks.prefix(Self.maxChunks))
        await context.progress("Subagent splitting \(request.label) into \(used.count) parts", kind: .agent)
        let specs = used.enumerated().map { index, chunk in
            var part = request
            part.text = chunk.text
            part.label = "\(request.label) part \(index + 1)/\(used.count)"
            return TaskSpec(key: "part\(index)", kind: WorkflowKind.extract, title: "Condense \(part.label)", input: (try? JSONValue.encode(part)) ?? .null)
        }
        let results = try await context.runChildren(specs)
        var merged: [Finding] = []
        var seen = Set<String>()
        var warnings: [TaskWarning] = []
        var failed: [TaskFailure] = []
        for index in used.indices {
            guard case .structured(let value)? = results["part\(index)"]?.value, let extract = try? value.decode(Extract.self) else {
                // A failed part is reported, never silently treated as "nothing relevant".
                let failure = results["part\(index)"]?.failures.first ?? TaskFailure(.dependencyFailed, "part \(index + 1) did not finish")
                failed.append(failure)
                warnings.append(.missingInput("\(request.label) part \(index + 1)/\(used.count) could not be condensed: \(failure.message)"))
                continue
            }
            for fact in extract.facts where seen.insert(fact.text.lowercased()).inserted {
                merged.append(fact)
            }
        }
        if failed.count == used.count, let first = failed.first {
            throw TaskFailure(.dependencyFailed, "No part of \(request.label) could be condensed: \(first.message)")
        }
        if chunks.count > used.count {
            warnings.append(.truncated("\(request.label): only the first \(used.count) of \(chunks.count) parts were condensed."))
        }
        let extract = Extract(relevant: !merged.isEmpty, facts: Array(merged.prefix(Self.maxMergedFacts)))
        return TaskResult(status: .completed, value: .structured(try JSONValue.encode(extract)), warnings: warnings)
    }
}
