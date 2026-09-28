import Foundation

/// Child admission and execution: a group of sibling specs becomes validated tasks that run concurrently as
/// their dependencies complete (spec §11.1).
extension Dispatcher {
    func runChildren(_ specs: [TaskSpec], parentID: TaskID, sessionID: SessionID) async throws -> [String: TaskResult] {
        guard let session = sessions[sessionID], let parent = session.tasks[parentID] else {
            throw TaskFailure(.invalidInput, "Unknown parent task.")
        }
        guard !session.isCancelled, !Task.isCancelled else { throw CancellationError() }
        let existing = session.childrenByParent[parentID]?.count ?? 0
        let ordered = try TaskGraph.validateGroup(specs, parentDepth: parent.depth, budget: session.ledger.limits, existingChildren: existing)
        guard !ordered.isEmpty else { return [:] }

        var ids: [String: TaskID] = [:]
        for spec in ordered { ids[spec.key] = TaskID() }
        let children = ordered.map { spec in
            MinieTask(
                id: ids[spec.key]!,
                parentID: parentID,
                depth: parent.depth + 1,
                kind: spec.kind,
                title: spec.title,
                input: spec.input,
                dependencies: spec.dependsOn.map {
                    TaskDependency(ids[$0]!, isRequired: !spec.optionalDependencies.contains($0), acceptsPartial: spec.acceptsPartialFrom.contains($0))
                },
                budget: spec.budget,
                priority: spec.priority
            )
        }
        // Defense in depth: validate the whole session graph including implicit parent waits.
        let nodes = (Array(session.tasks.values) + children).map {
            TaskGraph.Node(id: $0.id, parentID: $0.parentID, dependencies: $0.dependencies.map(\.taskID))
        }
        try TaskGraph.validateSession(nodes)
        try session.ledger.reserveTasks(children.count)

        for child in children {
            session.tasks[child.id] = child
            session.childrenByParent[parentID, default: []].append(child.id)
            await emitState(child, in: session)
        }
        await transition(parentID, to: .waitingForChildren, in: session)

        let results = await withTaskGroup(of: (String, TaskResult).self) { group in
            var results: [String: TaskResult] = [:]
            var started = Set<String>()
            while results.count < ordered.count {
                for spec in ordered where !started.contains(spec.key) && spec.dependsOn.allSatisfy({ results[$0] != nil }) {
                    started.insert(spec.key)
                    let id = ids[spec.key]!
                    switch Self.inputs(for: spec, from: results) {
                    case .blocked(let dependency):
                        let failure = TaskResult.failed(TaskFailure(.dependencyFailed, "Required input '\(dependency)' did not complete."))
                        group.addTask {
                            await self.finishWithoutRunning(id, failure, sessionID: sessionID)
                            return (spec.key, failure)
                        }
                    case .ready(let inputs, let warnings):
                        group.addTask {
                            (spec.key, await self.execute(id, sessionID: sessionID, dependencyResults: inputs, dependencyWarnings: warnings))
                        }
                    }
                }
                guard let (key, result) = await group.next() else { break }
                results[key] = result
            }
            return results
        }
        if session.tasks[parentID]?.state == .waitingForChildren {
            await transition(parentID, to: .running, in: session)
        }
        return results
    }

    enum DependencyInputs {
        case ready(inputs: [String: TaskResult], warnings: [TaskWarning])
        /// A required dependency did not produce a usable result.
        case blocked(dependency: String)
    }

    /// Dependency semantics (spec §11.1): required inputs block on failure, optional ones only warn, and a
    /// partial result counts as usable only where the consumer accepts it.
    static func inputs(for spec: TaskSpec, from results: [String: TaskResult]) -> DependencyInputs {
        var inputs: [String: TaskResult] = [:]
        var warnings: [TaskWarning] = []
        for dependency in spec.dependsOn {
            let result = results[dependency]!
            let usable = result.status == .completed || (result.status == .partial && spec.acceptsPartialFrom.contains(dependency))
            if usable {
                inputs[dependency] = result
            } else if spec.optionalDependencies.contains(dependency) {
                warnings.append(.missingInput("Optional input '\(dependency)' is unavailable (\(result.status.rawValue))."))
            } else {
                return .blocked(dependency: dependency)
            }
        }
        return .ready(inputs: inputs, warnings: warnings)
    }

    func finishWithoutRunning(_ taskID: TaskID, _ result: TaskResult, sessionID: SessionID) async {
        guard let session = sessions[sessionID] else { return }
        await finish(taskID, normalizeForCancellation(result, in: session), in: session)
    }
}
