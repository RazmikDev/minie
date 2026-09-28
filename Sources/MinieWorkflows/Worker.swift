import Foundation
import MinieCore
import MinieTools

/// The worker (dispatch) agent as a dispatcher task: its own context, fed only by the `WorkRequest`.
public struct WorkerHandler: TaskHandler {
    public let kind = WorkflowKind.worker
    public let retrySafety = RetrySafety.requiresReconciliation

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let request = try context.task.input.decode(WorkRequest.self)
        var worker = await WorkerRun(context, request: request)
        let outcome = try await worker.run()
        return TaskResult(
            status: outcome.report.status.completion,
            value: .structured(try JSONValue.encode(outcome.report)),
            warnings: outcome.warnings,
            sources: outcome.sources
        )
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
        let capacity = TokenEstimate.bytes(forTokens: await context.contextSize() / 2)

        // Child extractors fit if the tree has depth left and the session can pay for each chunk plus the reply.
        if request.text.utf8.count > capacity, await Subagents(context: context, extractCapacity: capacity).affords(children: Self.maxChunks) {
            return try await splitAndMerge(request, capacity: capacity, context: context)
        }
        var bounded = request
        var warnings: [TaskWarning] = []
        if request.text.utf8.count > capacity {
            bounded.text = request.text.prefixBytes(capacity)
            warnings.append(.truncated("Only the first \(capacity / 1024) KB of \(request.label) were condensed."))
        }
        let raw = try await context.generateStructured(Prompts.extract(bounded), schema: ExtractOutput.schema)
        let extract = try raw.decode(ExtractOutput.self).extract(source: request.source)
        return TaskResult(status: .completed, value: .structured(try JSONValue.encode(extract)), warnings: warnings)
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
            guard let extract = results["part\(index)"]?.value?.decoded(Extract.self) else {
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
