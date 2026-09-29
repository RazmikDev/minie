import Foundation

/// Admission rules for a group of children (spec §11.1): the tree stays within the session's depth and fan-out, and
/// every child's result comes back under its own key.
public enum TaskGraph {
    public static func validateGroup(_ specs: [TaskSpec], parentDepth: Int, budget: ExecutionBudget, existingChildren: Int = 0) throws(TaskFailure) {
        guard !specs.isEmpty else { return }
        guard parentDepth + 1 <= budget.maxDepth else {
            throw TaskFailure(.budgetExceeded, "Maximum task depth \(budget.maxDepth) would be exceeded.", details: ["limit": "depth"])
        }
        guard existingChildren + specs.count <= budget.maxChildrenPerTask else {
            throw TaskFailure(.budgetExceeded, "A task may own at most \(budget.maxChildrenPerTask) children.", details: ["limit": "children"])
        }
        var keys = Set<String>()
        for spec in specs {
            guard !spec.key.isEmpty else { throw TaskFailure(.invalidInput, "Task key must not be empty.") }
            guard keys.insert(spec.key).inserted else { throw TaskFailure(.invalidInput, "Duplicate task key '\(spec.key)'.") }
        }
    }
}
