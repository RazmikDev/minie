import Foundation
import MinieCore

/// The extractor (`ExtractRequest` → `Extract`): condenses one large output into the facts that help the goal, in a
/// fresh context. Text that fits its window is condensed by one guided generation (`worker.extract`); larger text is
/// split into chunks handled by child extractors (recursively, within depth and budget), whose facts are merged.
final class ExtractorActor: LocalActor, TaskActor, @unchecked Sendable {
    static let name = "Extractor"
    static let maxChunks = 4
    private static let maxMergedFacts = 12

    private let request: ExtractRequest

    init(_ context: TaskContext, request: ExtractRequest) {
        self.request = request
        super.init(context, role: Self.name)
    }

    /// Extractors run side by side, one per large output or chunk; the trace numbers them.
    static func traceName(under parent: String?) -> ActorName {
        ActorName(name, fansOut: true)
    }

    func run() async throws -> ActorOutcome<Extract> {
        let capacity = TokenEstimate.bytes(forTokens: await contextTokens() / 2)

        // Child extractors fit if the tree has depth left and the session can pay for each chunk plus the reply.
        if request.text.utf8.count > capacity, await ChildActors(context: context, extractCapacity: capacity).affords(children: Self.maxChunks) {
            return try await splitAndMerge(capacity: capacity)
        }
        var bounded = request
        var warnings: [TaskWarning] = []
        if request.text.utf8.count > capacity {
            bounded.text = request.text.prefixBytes(capacity)
            warnings.append(.truncated("Only the first \(capacity / 1024) KB of \(request.label) were condensed."))
        }
        let output = try await generate(Prompts.extract(bounded), schema: ExtractOutput.schema, as: ExtractOutput.self)
        return ActorOutcome(value: output.extract(source: request.source), warnings: warnings)
    }

    private func splitAndMerge(capacity: Int) async throws -> ActorOutcome<Extract> {
        let chunks = Chunker.split(request.text, maxBytes: capacity, firstLine: 1)
        let used = Array(chunks.prefix(Self.maxChunks))
        await context.progress("Extractor splitting \(request.label) into \(used.count) parts", kind: .actor)
        let specs = used.enumerated().map { index, chunk in
            var part = request
            part.text = chunk.text
            part.label = "\(request.label) part \(index + 1)/\(used.count)"
            return TaskSpec(part, key: "part\(index)", title: "Condense \(part.label)")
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
        return ActorOutcome(value: Extract(relevant: !merged.isEmpty, facts: Array(merged.prefix(Self.maxMergedFacts))), warnings: warnings)
    }
}
