import Foundation

/// Plan and graph validation (spec §11.1).
public enum TaskGraph {
    /// A node in a whole-session graph: its owner and explicit dependencies.
    public struct Node: Hashable, Sendable {
        public var id: TaskID
        public var parentID: TaskID?
        public var dependencies: [TaskID]

        public init(id: TaskID, parentID: TaskID?, dependencies: [TaskID]) {
            self.id = id
            self.parentID = parentID
            self.dependencies = dependencies
        }
    }

    /// Validates a proposed child group before admission and returns specs in a dependency-respecting order.
    ///
    /// Initial plans use sibling dependencies only, which excludes ancestor and cross-session edges by construction.
    public static func validateGroup(_ specs: [TaskSpec], parentDepth: Int, budget: ExecutionBudget, existingChildren: Int = 0) throws(TaskFailure) -> [TaskSpec] {
        guard !specs.isEmpty else { return [] }
        guard parentDepth + 1 <= budget.maxDepth else {
            throw TaskFailure(.budgetExceeded, "Maximum task depth \(budget.maxDepth) would be exceeded.", details: ["limit": "depth"])
        }
        guard existingChildren + specs.count <= budget.maxChildrenPerTask else {
            throw TaskFailure(
                .budgetExceeded,
                "A task may own at most \(budget.maxChildrenPerTask) children.",
                details: ["limit": "children"]
            )
        }
        var byKey: [String: TaskSpec] = [:]
        for spec in specs {
            guard !spec.key.isEmpty else { throw TaskFailure(.invalidInput, "Task key must not be empty.") }
            guard byKey.updateValue(spec, forKey: spec.key) == nil else {
                throw TaskFailure(.invalidInput, "Duplicate task key '\(spec.key)'.")
            }
        }
        for spec in specs {
            for dependency in spec.dependsOn {
                guard dependency != spec.key else {
                    throw TaskFailure(.invalidInput, "Task '\(spec.key)' depends on itself.")
                }
                guard byKey[dependency] != nil else {
                    throw TaskFailure(.invalidInput, "Task '\(spec.key)' depends on unknown task '\(dependency)'.")
                }
            }
            for key in spec.optionalDependencies.union(spec.acceptsPartialFrom) where !spec.dependsOn.contains(key) {
                throw TaskFailure(.invalidInput, "Task '\(spec.key)' qualifies '\(key)', which is not one of its dependencies.")
            }
        }
        // Kahn's algorithm, stable with respect to proposal order.
        var remaining = specs
        var ordered: [TaskSpec] = []
        var placed = Set<String>()
        while !remaining.isEmpty {
            guard let index = remaining.firstIndex(where: { $0.dependsOn.allSatisfy(placed.contains) }) else {
                let keys = remaining.map(\.key).sorted().joined(separator: ", ")
                throw TaskFailure(.invalidInput, "Task dependencies contain a cycle among: \(keys).")
            }
            let spec = remaining.remove(at: index)
            placed.insert(spec.key)
            ordered.append(spec)
        }
        return ordered
    }

    /// Validates a whole-session graph including implicit parent→child completion waits.
    ///
    /// A parent waits for its children; a consumer waits for its dependencies. Any cycle in the union of these
    /// "waits for" edges is a deadlock. Dependencies on an ancestor are rejected (the ancestor waits for the
    /// descendant, so the descendant can never observe it finished).
    public static func validateSession(_ nodes: [Node]) throws(TaskFailure) {
        var byID: [TaskID: Node] = [:]
        for node in nodes {
            guard byID.updateValue(node, forKey: node.id) == nil else {
                throw TaskFailure(.invalidInput, "Duplicate task identifier \(node.id).")
            }
        }
        var roots = 0
        var waitsFor: [TaskID: [TaskID]] = [:]
        for node in nodes {
            if let parent = node.parentID {
                guard byID[parent] != nil else {
                    throw TaskFailure(.invalidInput, "Task \(node.id) has unknown parent \(parent).")
                }
                waitsFor[parent, default: []].append(node.id)
            } else {
                roots += 1
            }
            for dependency in node.dependencies {
                guard byID[dependency] != nil else {
                    throw TaskFailure(.invalidInput, "Task \(node.id) depends on unknown or cross-session task \(dependency).")
                }
                if isAncestor(dependency, of: node.id, in: byID) {
                    throw TaskFailure(.invalidInput, "Task \(node.id) depends on its ancestor \(dependency).")
                }
                waitsFor[node.id, default: []].append(dependency)
            }
        }
        guard roots == 1 else {
            throw TaskFailure(.invalidInput, "A session must have exactly one root task (found \(roots)).")
        }
        // Iterative three-color DFS for cycle detection.
        enum Mark { case visiting, done }
        var marks: [TaskID: Mark] = [:]
        for start in nodes.map(\.id) where marks[start] == nil {
            var stack: [(TaskID, Int)] = [(start, 0)]
            marks[start] = .visiting
            while let (current, index) = stack.last {
                let edges = waitsFor[current] ?? []
                if index < edges.count {
                    stack[stack.count - 1].1 += 1
                    let next = edges[index]
                    switch marks[next] {
                    case .visiting:
                        throw TaskFailure(.invalidInput, "Task graph deadlocks: \(current) waits for \(next), which transitively waits for it.")
                    case .done:
                        continue
                    case nil:
                        marks[next] = .visiting
                        stack.append((next, 0))
                    }
                } else {
                    marks[current] = .done
                    stack.removeLast()
                }
            }
        }
    }

    static func isAncestor(_ candidate: TaskID, of id: TaskID, in nodes: [TaskID: Node]) -> Bool {
        var cursor = nodes[id]?.parentID
        var steps = 0
        while let current = cursor, steps <= nodes.count {
            if current == candidate { return true }
            cursor = nodes[current]?.parentID
            steps += 1
        }
        return false
    }
}
