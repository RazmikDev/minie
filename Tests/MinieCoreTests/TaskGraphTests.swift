import Testing
@testable import MinieCore

@Suite struct TaskStateTests {
    @Test func terminalStatesAreImmutable() {
        let finished = TaskState.finished(.completed(.text("x")))
        #expect(!finished.canTransition(to: .running))
        #expect(!finished.canTransition(to: .finished(.cancelled())))
        #expect(!finished.canTransition(to: .pending))
    }

    @Test func tasksRunRetryAndFinish() {
        #expect(TaskState.pending.canTransition(to: .running))
        #expect(TaskState.running.canTransition(to: .pending), "a retry returns the task to pending")
        #expect(TaskState.pending.canTransition(to: .finished(.cancelled())))
        #expect(TaskState.running.canTransition(to: .finished(.completed(nil))))
    }
}

@Suite struct TaskGraphTests {
    let budget = ExecutionBudget.standard

    func spec(_ key: String) -> TaskSpec {
        TaskSpec(key: key, kind: "k", title: key)
    }

    @Test func rejectsEmptyAndDuplicateKeys() {
        #expect(throws: TaskFailure.self) { try TaskGraph.validateGroup([spec("")], parentDepth: 0, budget: budget) }
        #expect(throws: TaskFailure.self) { try TaskGraph.validateGroup([spec("a"), spec("a")], parentDepth: 0, budget: budget) }
        #expect(throws: Never.self) { try TaskGraph.validateGroup([spec("a"), spec("b")], parentDepth: 0, budget: budget) }
    }

    @Test func enforcesDepthAndFanOut() {
        #expect(throws: TaskFailure.self) { try TaskGraph.validateGroup([spec("a")], parentDepth: 4, budget: budget) }
        let nine = (0 ..< 9).map { spec("t\($0)") }
        #expect(throws: TaskFailure.self) { try TaskGraph.validateGroup(nine, parentDepth: 0, budget: budget) }
        #expect(throws: TaskFailure.self) {
            try TaskGraph.validateGroup([spec("x")], parentDepth: 0, budget: budget, existingChildren: 8)
        }
    }
}
