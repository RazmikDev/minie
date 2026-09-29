import Foundation
import MinieTesting
import Testing
@testable import MinieCore

/// Signals once a condition has been reached inside a handler.
actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

@Suite struct CancellationTests {
    /// A07: cancellation during model and child work stops admission, cancels owned work and yields exactly one result.
    @Test func cancellingNestedTreeYieldsOneCancelledResult() async throws {
        let model = FakeModel { _ in .hang(after: ["partial "]) }
        let started = Gate()
        let childStarts = Counter()
        let leaf = ClosureHandler("leaf") { context in
            childStarts.increment()
            await started.open()
            return .completed(.text(try await context.generateText(ModelRequest(templateID: "t", instructions: "", prompt: "p"), streamToUser: true)))
        }
        let middle = ClosureHandler("middle") { context in
            let results = try await context.runChildren([
                TaskSpec(key: "l1", kind: "leaf", title: "l1"),
                TaskSpec(key: "l2", kind: "leaf", title: "l2", dependsOn: ["l1"]),
            ])
            return .completed(results["l2"]?.value)
        }
        let root = ClosureHandler("root") { context in
            let results = try await context.runChildren([TaskSpec(key: "m", kind: "middle", title: "m")])
            return .completed(results["m"]?.value)
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [root, middle, leaf], model: model))
        let recorder = EventRecorder()
        let sessionID = SessionID()
        let run = Task { await dispatcher.run(makeRequest("root"), policy: SessionPolicy(), sessionID: sessionID, sink: recorder) }
        await started.wait()
        await dispatcher.cancel(sessionID)
        let result = await run.value

        #expect(result.status == .cancelled)
        #expect(childStarts.current == 1, "l2 must not start after cancellation")
        let events = await recorder.events
        #expect(events.filter { $0.type == "sessionFinished" }.count == 1)
        #expect(events.last?.type == "sessionFinished")
        let tasks = await dispatcher.tasks(of: sessionID)
        #expect(tasks.allSatisfy { $0.state.isTerminal })
        #expect(tasks.allSatisfy { $0.result?.status == .cancelled })
    }

    @Test func cancellingTheCallerCancelsTheSession() async throws {
        let started = Gate()
        let handler = ClosureHandler("wait") { _ in
            await started.open()
            try await Task.sleep(for: .seconds(30))
            return .completed(nil)
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [handler]))
        let run = Task { await dispatcher.run(makeRequest("wait"), policy: SessionPolicy()) }
        await started.wait()
        run.cancel()
        let result = await run.value
        #expect(result.status == .cancelled)
    }

    @Test func deadlineWithUsefulOutputIsPartialOtherwiseFailed() async throws {
        let clock = ManualClock()
        let useful = ClosureHandler("useful") { _ in
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {}
            return TaskResult(status: .cancelled, value: .text("draft"))
        }
        let useless = ClosureHandler("useless") { _ in
            try await Task.sleep(for: .seconds(30))
            return .completed(nil)
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [useful, useless], clock: clock))
        let policy = SessionPolicy(budget: .capped)

        let first = Task { await dispatcher.run(makeRequest("useful"), policy: policy) }
        try await clock.waitForSleepers(1)
        await clock.advance(by: .seconds(61))
        let partial = await first.value
        #expect(partial.status == .partial)
        #expect(partial.output == .text("draft"))
        #expect(partial.failures.contains { $0.code == .timeout })

        let second = Task { await dispatcher.run(makeRequest("useless"), policy: policy) }
        try await clock.waitForSleepers(1)
        await clock.advance(by: .seconds(61))
        let failed = await second.value
        #expect(failed.status == .failed)
        #expect(failed.failures.contains { $0.code == .timeout })
    }

    @Test func lateModelOutputIsDiscardedAfterCancellation() async throws {
        let model = FakeModel { _ in .hang(after: ["a", "b"]) }
        let started = Gate()
        let handler = ClosureHandler("chat") { context in
            await started.open()
            return .completed(.text(try await context.generateText(ModelRequest(templateID: "t", instructions: "", prompt: "p"), streamToUser: true)))
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [handler], model: model))
        let recorder = EventRecorder()
        let sessionID = SessionID()
        let run = Task { await dispatcher.run(makeRequest("chat"), policy: SessionPolicy(), sessionID: sessionID, sink: recorder) }
        await started.wait()
        try await Task.sleep(for: .milliseconds(20))
        await dispatcher.cancel(sessionID)
        let result = await run.value
        #expect(result.status == .cancelled)
        #expect(result.output == nil, "Truncated streamed text must not be presented as a completed answer")
    }
}

@Suite struct PermissionFlowTests {
    static func writeTool(applied: Counter) -> FakeTool {
        FakeTool(name: "files.write", risk: .localMutation, retrySafety: .requiresReconciliation, effects: { args in
            ToolEffects(effects: .localMutation, paths: [args["path"]?.stringValue ?? "/"])
        }) { args, context in
            applied.increment()
            return ToolOutcome("ok", effects: [EffectRecord(summary: "wrote", effects: .localMutation, outcome: .applied, taskID: context.taskID)])
        }
    }

    static func writer(_ tool: FakeTool, times: Int = 1) -> ClosureHandler {
        ClosureHandler("write") { context in
            for index in 0 ..< times {
                _ = try await context.invoke(tool, ["path": "/repo/file.txt", "n": .number(Double(index % 1))])
            }
            return .completed(.text("written"))
        }
    }

    @Test func noninteractiveReturnsPermissionRequiredImmediately() async {
        let applied = Counter()
        let prompter = ScriptedPrompter([.allow(.once)])
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [Self.writer(Self.writeTool(applied: applied))], prompter: prompter))
        let result = await dispatcher.run(makeRequest("write"), policy: SessionPolicy(interactive: false))
        #expect(result.failures.first?.code == .permissionRequired)
        #expect(applied.current == 0)
        #expect(prompter.requests.isEmpty)
    }

    @Test func sessionGrantIsReusedWithinTheSession() async {
        let applied = Counter()
        let prompter = ScriptedPrompter([.allow(.session)])
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [Self.writer(Self.writeTool(applied: applied), times: 3)], prompter: prompter))
        let recorder = EventRecorder()
        let result = await dispatcher.run(makeRequest("write"), policy: SessionPolicy(), sink: recorder)
        #expect(result.status == .completed)
        #expect(applied.current == 3)
        #expect(prompter.requests.count == 1)
        #expect(result.effects.filter { $0.outcome == .applied }.count == 3)
        let types = await recorder.types
        #expect(types.filter { $0 == "permissionRequested" }.count == 1)
        #expect(types.filter { $0 == "permissionResolved" }.count == 1)
    }

    @Test func denialIsNotReinterpretedAndNothingRuns() async {
        let applied = Counter()
        let prompter = ScriptedPrompter([.deny])
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [Self.writer(Self.writeTool(applied: applied))], prompter: prompter))
        let result = await dispatcher.run(makeRequest("write"), policy: SessionPolicy())
        #expect(result.failures.first?.code == .permissionDenied)
        #expect(applied.current == 0)
    }

    @Test func readOnlyBlocksMutationWithoutPrompting() async {
        let applied = Counter()
        let prompter = ScriptedPrompter([.allow(.once)])
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [Self.writer(Self.writeTool(applied: applied))], prompter: prompter))
        let result = await dispatcher.run(makeRequest("write"), policy: SessionPolicy(readOnly: true))
        #expect(result.failures.first?.code == .permissionDenied)
        #expect(prompter.requests.isEmpty)
    }

    @Test func deadlinePausesWhileOnlyWaitingForPermission() async throws {
        let clock = ManualClock()
        let applied = Counter()
        let prompter = SlowPrompter(clock: clock, wait: .seconds(120), decision: .allow(.once))
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [Self.writer(Self.writeTool(applied: applied))], clock: clock, prompter: prompter))
        let run = Task { await dispatcher.run(makeRequest("write"), policy: SessionPolicy(budget: .capped)) }
        // Watchdog stops while paused; only the prompter (and approval-timeout timer) sleep.
        try await prompter.waitUntilAsked()
        try await clock.waitForSleepers(2)
        await clock.advance(by: .seconds(120))
        let result = await run.value
        #expect(result.status == .completed, "120 s of approval wait must not consume the 60 s Instant deadline")
        #expect(applied.current == 1)
    }

    @Test func pendingApprovalIsInvalidatedByCancellation() async throws {
        let applied = Counter()
        let prompter = ScriptedPrompter([.allow(.once)], hang: true)
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [Self.writer(Self.writeTool(applied: applied))], prompter: prompter))
        let recorder = EventRecorder()
        let sessionID = SessionID()
        let run = Task { await dispatcher.run(makeRequest("write"), policy: SessionPolicy(), sessionID: sessionID, sink: recorder) }
        while prompter.requests.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        await dispatcher.cancel(sessionID)
        let result = await run.value
        #expect(result.status == .cancelled)
        #expect(applied.current == 0)
        let resolved = await recorder.events.compactMap { event -> PermissionDecision? in
            if case .permissionResolved(_, let decision) = event.payload { return decision }
            return nil
        }
        #expect(resolved == [.deny])
    }
}

/// Prompter that answers after `wait` on the injected clock.
final class SlowPrompter: PermissionPrompter, Sendable {
    let clock: ManualClock
    let wait: Duration
    let decision: PermissionDecision
    let asked = Counter()

    init(clock: ManualClock, wait: Duration, decision: PermissionDecision) {
        self.clock = clock
        self.wait = wait
        self.decision = decision
    }

    func decide(_ request: PermissionRequest) async -> PermissionDecision {
        asked.increment()
        try? await clock.sleep(for: wait)
        return decision
    }

    func waitUntilAsked() async throws {
        while asked.current == 0 { try await Task.sleep(for: .milliseconds(1)) }
    }
}

@Suite struct ToolExecutionTests {
    /// A08: a timeout after a possible mutation is `effectUnknown` and is never replayed.
    @Test func mutationTimeoutIsEffectUnknownAndNotRetried() async throws {
        let clock = ManualClock()
        let attempts = Counter()
        let tool = FakeTool(name: "files.write", risk: .localMutation, retrySafety: .requiresReconciliation, timeout: .seconds(5), effects: { _ in
            ToolEffects(effects: .localMutation, paths: ["/repo/a"])
        }) { _, _ in
            attempts.increment()
            // Ignores cancellation, as an uncooperative adapter might.
            while true { try? await Task.sleep(for: .milliseconds(5)); if attempts.current > 100 { break } }
            return ToolOutcome("late")
        }
        let handler = ClosureHandler("write") { context in
            _ = try await context.invoke(tool, .null)
            return .completed(nil)
        }
        let prompter = ScriptedPrompter([.allow(.once)])
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [handler], clock: clock, prompter: prompter))
        let run = Task { await dispatcher.run(makeRequest("write"), policy: SessionPolicy()) }
        while attempts.current == 0 { try await Task.sleep(for: .milliseconds(1)) }
        // Only the tool's timeout sleeps: sessions have no deadline watchdog by default.
        try await clock.waitForSleepers(1)
        await clock.advance(by: .seconds(6))
        let result = await run.value
        #expect(result.failures.first?.code == .effectUnknown)
        #expect(result.effects.contains { $0.outcome == .unknown })
        #expect(attempts.current == 1)
    }

    @Test func readOnlyToolTimeoutIsTransient() async throws {
        let clock = ManualClock()
        let tool = FakeTool(name: "files.read", timeout: .seconds(1), effects: { _ in ToolEffects(effects: .localRead, paths: ["/w/a"]) }) { _, _ in
            try await Task.sleep(for: .seconds(30))
            return ToolOutcome("never")
        }
        let handler = ClosureHandler("read", retrySafety: .requiresReconciliation) { context in
            _ = try await context.invoke(tool, .null)
            return .completed(nil)
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [handler], clock: clock))
        let run = Task { await dispatcher.run(makeRequest("read"), policy: SessionPolicy(workspaceRoots: ["/w"])) }
        // Only the tool's timeout sleeps: sessions have no deadline watchdog by default.
        try await clock.waitForSleepers(1)
        await clock.advance(by: .seconds(2))
        let result = await run.value
        #expect(result.failures.first?.code == .timeout)
        #expect(result.failures.first?.recovery == .transient)
    }

    @Test func unavailableToolDoesNotAffectOthers() async {
        let git = FakeTool(name: "git", availability: .unavailable(reason: "git not installed")) { _, _ in ToolOutcome("x") }
        let list = FakeTool(name: "files.list", effects: { _ in ToolEffects(effects: .localRead, paths: ["/w"]) }) { _, _ in ToolOutcome("a b") }
        let handler = ClosureHandler("mixed") { context in
            var warnings: [TaskWarning] = []
            do { _ = try await context.invoke(git, .null) } catch let failure as TaskFailure {
                warnings.append(TaskWarning(failure.code.rawValue, failure.message))
            }
            let listing = try await context.invoke(list, .null)
            return TaskResult(status: .partial, value: .structured(listing.value), warnings: warnings, missingCapabilities: ["git"])
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [handler]))
        let result = await dispatcher.run(makeRequest("mixed"), policy: SessionPolicy(workspaceRoots: ["/w"]))
        #expect(result.status == .partial)
        #expect(result.output == .structured("a b"))
        #expect(result.warnings.first?.code == "toolUnavailable")
    }

    @Test func mutationsAreSerialized() async throws {
        let active = Counter()
        let maxActive = Counter()
        let tool = FakeTool(name: "files.write", risk: .localMutation, retrySafety: .requiresReconciliation, effects: { _ in
            ToolEffects(effects: .localMutation, paths: ["/w/x"])
        }) { _, _ in
            let now = active.increment()
            maxActive.raise(to: now)
            try await Task.sleep(for: .milliseconds(10))
            active.decrement()
            return ToolOutcome("ok")
        }
        let child = ClosureHandler("child") { context in
            _ = try await context.invoke(tool, .null)
            return .completed(nil)
        }
        let root = ClosureHandler("root") { context in
            _ = try await context.runChildren((0 ..< 4).map { TaskSpec(key: "\($0)", kind: "child", title: "w") })
            return .completed(nil)
        }
        let prompter = ScriptedPrompter([.allow(.session)])
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [root, child], prompter: prompter))
        _ = await dispatcher.run(makeRequest("root"), policy: SessionPolicy())
        #expect(maxActive.current == 1)
    }
}

