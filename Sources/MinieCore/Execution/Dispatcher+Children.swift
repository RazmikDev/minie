import Foundation

/// Child admission and execution: a group of sibling specs becomes validated tasks that run concurrently (spec
/// §11.1). The parent waits for all of them without holding a concurrency slot.
extension Dispatcher {
    func runChildren(_ specs: [TaskSpec], parentID: TaskID, sessionID: SessionID) async throws -> [String: TaskResult] {
        guard let session = sessions[sessionID], let parent = session.tasks[parentID] else {
            throw TaskFailure(.invalidInput, "Unknown parent task.")
        }
        guard !session.isCancelled, !Task.isCancelled else { throw CancellationError() }
        let existing = session.childrenByParent[parentID]?.count ?? 0
        try TaskGraph.validateGroup(specs, parentDepth: parent.depth, budget: session.ledger.limits, existingChildren: existing)
        guard !specs.isEmpty else { return [:] }
        try session.ledger.reserveTasks(specs.count)

        let children = specs.map { spec in
            (spec.key, MinieTask(parentID: parentID, depth: parent.depth + 1, kind: spec.kind, title: spec.title, input: spec.input))
        }
        for (_, child) in children {
            session.tasks[child.id] = child
            session.childrenByParent[parentID, default: []].append(child.id)
            await emitState(child, in: session)
        }
        return await withTaskGroup(of: (String, TaskResult).self) { group in
            for (key, child) in children {
                group.addTask { (key, await self.execute(child.id, sessionID: sessionID)) }
            }
            var results: [String: TaskResult] = [:]
            for await (key, result) in group { results[key] = result }
            return results
        }
    }
}
