import Testing
@testable import MinieCore

@Suite struct TaskStateTests {
    @Test func terminalStatesAreImmutable() {
        let finished = TaskState.finished(.completed(.text("x")))
        #expect(!finished.canTransition(to: .running))
        #expect(!finished.canTransition(to: .finished(.cancelled())))
        #expect(!finished.canTransition(to: .pending))
    }

    @Test func onlyRunningWorkMayWait() {
        #expect(TaskState.running.canTransition(to: .waitingForChildren))
        #expect(TaskState.running.canTransition(to: .waitingForPermission(PermissionRequestID())))
        #expect(!TaskState.pending.canTransition(to: .waitingForChildren))
        #expect(!TaskState.pending.canTransition(to: .waitingForPermission(PermissionRequestID())))
    }

    @Test func waitingResolvesBackToSchedulable() {
        #expect(TaskState.waitingForChildren.canTransition(to: .pending))
        #expect(TaskState.waitingForPermission(PermissionRequestID()).canTransition(to: .pending))
        #expect(TaskState.pending.canTransition(to: .finished(.cancelled())))
        #expect(TaskState.waitingForChildren.canTransition(to: .finished(.cancelled())))
    }
}

@Suite struct TaskGraphTests {
    let budget = ExecutionBudget.profile(.standard)

    func spec(_ key: String, _ deps: [String] = []) -> TaskSpec {
        TaskSpec(key: key, kind: "k", title: key, dependsOn: deps)
    }

    @Test func ordersByDependencies() throws {
        let ordered = try TaskGraph.validateGroup([spec("c", ["a", "b"]), spec("a"), spec("b", ["a"])], parentDepth: 0, budget: budget)
        #expect(ordered.map(\.key) == ["a", "b", "c"])
    }

    @Test func rejectsCycles() {
        #expect(throws: TaskFailure.self) {
            try TaskGraph.validateGroup([spec("a", ["b"]), spec("b", ["a"])], parentDepth: 0, budget: budget)
        }
    }

    @Test func rejectsSelfUnknownAndDuplicate() {
        #expect(throws: TaskFailure.self) { try TaskGraph.validateGroup([spec("a", ["a"])], parentDepth: 0, budget: budget) }
        #expect(throws: TaskFailure.self) { try TaskGraph.validateGroup([spec("a", ["zzz"])], parentDepth: 0, budget: budget) }
        #expect(throws: TaskFailure.self) { try TaskGraph.validateGroup([spec("a"), spec("a")], parentDepth: 0, budget: budget) }
    }

    @Test func rejectsQualifierForNonDependency() {
        var s = spec("a")
        s.optionalDependencies = ["b"]
        #expect(throws: TaskFailure.self) { try TaskGraph.validateGroup([s, spec("b")], parentDepth: 0, budget: budget) }
    }

    @Test func enforcesDepthAndFanOut() {
        #expect(throws: TaskFailure.self) { try TaskGraph.validateGroup([spec("a")], parentDepth: 4, budget: budget) }
        let nine = (0 ..< 9).map { spec("t\($0)") }
        #expect(throws: TaskFailure.self) { try TaskGraph.validateGroup(nine, parentDepth: 0, budget: budget) }
        #expect(throws: TaskFailure.self) {
            try TaskGraph.validateGroup([spec("x")], parentDepth: 0, budget: budget, existingChildren: 8)
        }
    }

    @Test func sessionGraphRejectsAncestorDependency() {
        let root = TaskID(), child = TaskID(), grandchild = TaskID()
        let nodes = [
            TaskGraph.Node(id: root, parentID: nil, dependencies: []),
            TaskGraph.Node(id: child, parentID: root, dependencies: []),
            TaskGraph.Node(id: grandchild, parentID: child, dependencies: [root]),
        ]
        #expect(throws: TaskFailure.self) { try TaskGraph.validateSession(nodes) }
    }

    /// Explicit edges alone are acyclic, but the implicit parent→child wait closes a cycle.
    @Test func sessionGraphDetectsImplicitParentWaitDeadlock() {
        let root = TaskID(), a = TaskID(), b = TaskID(), bChild = TaskID()
        let nodes = [
            TaskGraph.Node(id: root, parentID: nil, dependencies: []),
            TaskGraph.Node(id: a, parentID: root, dependencies: [b]),
            TaskGraph.Node(id: b, parentID: root, dependencies: []),
            TaskGraph.Node(id: bChild, parentID: b, dependencies: []),
        ]
        #expect(throws: Never.self) { try TaskGraph.validateSession(nodes) }
        // Explicit edges a→b and bChild→a are acyclic, but b waits for bChild: a → b → bChild → a.
        var cyclic = nodes
        cyclic[3] = TaskGraph.Node(id: bChild, parentID: b, dependencies: [a])
        #expect(throws: TaskFailure.self) { try TaskGraph.validateSession(cyclic) }
    }

    @Test func sessionGraphRejectsUnknownAndMultipleRoots() {
        let root = TaskID()
        #expect(throws: TaskFailure.self) {
            try TaskGraph.validateSession([TaskGraph.Node(id: root, parentID: nil, dependencies: [TaskID()])])
        }
        #expect(throws: TaskFailure.self) {
            try TaskGraph.validateSession([
                TaskGraph.Node(id: root, parentID: nil, dependencies: []),
                TaskGraph.Node(id: TaskID(), parentID: nil, dependencies: []),
            ])
        }
    }
}
