import Foundation
import MinieTesting
import Testing
@testable import MinieCore

func makeRequest(_ kind: TaskKind, _ text: String = "request") -> SessionRequest {
    SessionRequest(text: text, rootKind: kind, interface: .test)
}

@Suite struct DispatcherBasicsTests {
    @Test func deterministicTaskCompletesWithOrderedEventsAndOneFinalResult() async throws {
        let handler = ClosureHandler("echo") { context in
            await context.progress("working")
            return .completed(.text("hello"))
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [handler]))
        let recorder = EventRecorder()
        let result = await dispatcher.run(makeRequest("echo"), policy: SessionPolicy(), sink: recorder)

        #expect(result.status == .completed)
        #expect(result.output == .text("hello"))
        #expect(result.usage.tasks == 1)
        let events = await recorder.events
        #expect(events.first?.type == "sessionStarted")
        #expect(events.last?.type == "sessionFinished")
        #expect(events.filter { $0.type == "sessionFinished" }.count == 1)
        #expect(events.map(\.sequence) == Array(1 ... UInt64(events.count)))
        #expect(events.allSatisfy { $0.sessionID == result.sessionID && $0.schemaVersion == 1 })
    }

    @Test func unknownKindFailsWithUnsupportedCapability() async {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: []))
        let result = await dispatcher.run(makeRequest("missing"), policy: SessionPolicy())
        #expect(result.status == .failed)
        #expect(result.failures.first?.code == .unsupportedCapability)
    }

    @Test func modelUnavailableFailsModelTasksOnly() async {
        let model = FakeModel(availability: .unavailable(reason: "appleIntelligenceNotEnabled"), respond: { _ in .text(["x"]) })
        let modelTask = ClosureHandler("chat") { context in
            .completed(.text(try await context.generateText(ModelRequest(templateID: "t", instructions: "", prompt: "hi"))))
        }
        let deterministic = ClosureHandler("list") { _ in .completed(.text("a b c")) }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [modelTask, deterministic], model: model))

        let failed = await dispatcher.run(makeRequest("chat"), policy: SessionPolicy())
        #expect(failed.failures.first?.code == .modelUnavailable)
        let ok = await dispatcher.run(makeRequest("list"), policy: SessionPolicy())
        #expect(ok.status == .completed)
    }

    @Test func streamsProvisionalDeltasAndCountsGenerations() async throws {
        let model = FakeModel { _ in .text(["Hel", "lo", "!"]) }
        let handler = ClosureHandler("chat") { context in
            .completed(.text(try await context.generateText(ModelRequest(templateID: "t", instructions: "", prompt: "hi"), streamToUser: true)))
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [handler], model: model))
        let recorder = EventRecorder()
        let result = await dispatcher.run(makeRequest("chat"), policy: SessionPolicy(), sink: recorder)
        #expect(result.output == .text("Hello!"))
        #expect(result.usage.generations == 1)
        let deltas = await recorder.events.compactMap { event -> String? in
            if case .outputDelta(let text, let provisional) = event.payload, provisional { return text }
            return nil
        }
        #expect(deltas.joined() == "Hello!")
    }

    @Test func reportsEachGenerationForTheTaskThatAskedForIt() async throws {
        let model = FakeModel(reply: "ok")
        let handler = ClosureHandler("chat") { context in
            _ = try await context.generateText(ModelRequest(templateID: "think.decide", instructions: "", prompt: "a"))
            return .completed(.text(try await context.generateText(ModelRequest(templateID: "chat.reply", instructions: "", prompt: "b"))))
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [handler], model: model))
        let recorder = EventRecorder()
        _ = await dispatcher.run(makeRequest("chat"), policy: SessionPolicy(), sink: recorder)
        let events = await recorder.events
        let task = events.first { if case .taskStateChanged = $0.payload { true } else { false } }?.taskID
        let generations = events.compactMap { event -> (String, TaskID?, String?)? in
            if case .generation(let purpose, _, _, let failure) = event.payload { return (purpose, event.taskID, failure) }
            return nil
        }
        #expect(generations.map(\.0) == ["think.decide", "chat.reply"], "in the order the model served them")
        #expect(generations.allSatisfy { $0.1 == task && $0.2 == nil })
    }
}

@Suite struct DispatcherBudgetTests {
    @Test func generationBudgetIsSessionWideAcrossChildren() async throws {
        let model = FakeModel(reply: "ok")
        let child = ClosureHandler("child") { context in
            _ = try await context.generateText(ModelRequest(templateID: "t", instructions: "", prompt: "x"))
            return .completed(.text("done"))
        }
        let root = ClosureHandler("root") { context in
            let results = try await context.runChildren((0 ..< 4).map { TaskSpec(key: "c\($0)", kind: "child", title: "c\($0)") })
            let completed = results.values.filter { $0.status == .completed }.count
            let exhausted = results.values.filter { $0.failures.contains { $0.code == .budgetExceeded } }.count
            return .completed(.structured(["completed": .number(Double(completed)), "exhausted": .number(Double(exhausted))]))
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [root, child], model: model))
        // The capped budget allows 2 generations for the whole session.
        let result = await dispatcher.run(makeRequest("root"), policy: SessionPolicy(budget: .capped))
        guard case .structured(let value) = result.output else { Issue.record("no output"); return }
        #expect(value["completed"]?.intValue == 2)
        #expect(value["exhausted"]?.intValue == 2)
        #expect(result.usage.generations == 2)
    }

    @Test func taskAdmissionIsAllOrNothing() async throws {
        let child = ClosureHandler("child") { _ in .completed(.text("x")) }
        let root = ClosureHandler("root") { context in
            do {
                _ = try await context.runChildren((0 ..< 8).map { TaskSpec(key: "c\($0)", kind: "child", title: "c") })
                return .completed(.text("admitted"))
            } catch let failure as TaskFailure {
                return .failed(failure)
            }
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [root, child]))
        // Capped: 8 tasks including root → 8 children cannot fit.
        let result = await dispatcher.run(makeRequest("root"), policy: SessionPolicy(budget: .capped))
        #expect(result.failures.first?.code == .budgetExceeded)
        #expect(result.usage.tasks == 1)
    }

    @Test func transientFailuresRetryAtMostTwiceAndCount() async throws {
        let attempts = Counter()
        let flaky = ClosureHandler("flaky") { _ in
            attempts.increment()
            throw TaskFailure(.networkUnavailable, "offline", recovery: .transient)
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [flaky]))
        let result = await dispatcher.run(makeRequest("flaky"), policy: SessionPolicy())
        #expect(attempts.current == 3)
        #expect(result.usage.retries == 2)
        #expect(result.status == .failed)
    }

    @Test func tasksRequiringReconciliationAreNotRetried() async throws {
        let attempts = Counter()
        let mutation = ClosureHandler("mutate", retrySafety: .requiresReconciliation) { _ in
            attempts.increment()
            throw TaskFailure(.timeout, "slow", recovery: .transient)
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [mutation]))
        _ = await dispatcher.run(makeRequest("mutate"), policy: SessionPolicy())
        #expect(attempts.current == 1)
    }
}

@Suite struct DispatcherDependencyTests {
    /// A03: multiple-file extraction as a validated DAG within counters; a failing child does not deadlock the parent.
    @Test func dagRespectsDependenciesAndFailuresDoNotDeadlock() async throws {
        let order = OrderLog()
        let extract = ClosureHandler("extract") { context in
            let name = context.task.input.stringValue ?? "?"
            await order.append(name)
            if name == "bad" { throw TaskFailure(.toolExecutionFailed, "unreadable") }
            return .completed(.text("facts:\(name)"))
        }
        let synthesize = ClosureHandler("synthesize") { context in
            await order.append("synthesize")
            let facts = context.dependencyResults.values.compactMap { $0.value?.text }.sorted()
            return .completed(.text(facts.joined(separator: ",")))
        }
        let strict = ClosureHandler("strict") { _ in .completed(.text("never")) }
        let root = ClosureHandler("root") { context in
            let results = try await context.runChildren([
                TaskSpec(key: "a", kind: "extract", title: "a", input: "a"),
                TaskSpec(key: "b", kind: "extract", title: "b", input: "b"),
                TaskSpec(key: "bad", kind: "extract", title: "bad", input: "bad"),
                TaskSpec(key: "syn", kind: "synthesize", title: "syn", dependsOn: ["a", "b", "bad"], optionalDependencies: ["bad"]),
                TaskSpec(key: "strict", kind: "strict", title: "strict", dependsOn: ["bad"]),
            ])
            return TaskResult(
                status: .partial,
                value: results["syn"]?.value,
                warnings: results["syn"]?.warnings ?? [],
                failures: results["strict"]?.failures ?? []
            )
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [root, extract, synthesize, strict]))
        let result = await dispatcher.run(makeRequest("root"), policy: SessionPolicy())

        #expect(result.output == .text("facts:a,facts:b"))
        #expect(result.warnings.contains { $0.code == "missingInput" })
        #expect(result.failures.first?.code == .dependencyFailed)
        let log = await order.entries
        #expect(log.last == "synthesize")
        #expect(!log.contains("never"))
        let tasks = await dispatcher.tasks(of: result.sessionID)
        #expect(tasks.count == 6)
        #expect(tasks.allSatisfy { $0.state.isTerminal })
    }

    @Test func acceptsPartialOnlyWhenDeclared() async throws {
        let producer = ClosureHandler("producer") { _ in TaskResult(status: .partial, value: .text("half")) }
        let consumer = ClosureHandler("consumer") { context in .completed(context.dependencyResults["p"]?.value) }
        let root = ClosureHandler("root") { context in
            let results = try await context.runChildren([
                TaskSpec(key: "p", kind: "producer", title: "p"),
                TaskSpec(key: "yes", kind: "consumer", title: "yes", dependsOn: ["p"], acceptsPartialFrom: ["p"]),
                TaskSpec(key: "no", kind: "consumer", title: "no", dependsOn: ["p"]),
            ])
            return .completed(.structured([
                "yes": .string(results["yes"]!.status.rawValue),
                "no": .string(results["no"]!.status.rawValue),
            ]))
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [root, producer, consumer]))
        let result = await dispatcher.run(makeRequest("root"), policy: SessionPolicy())
        guard case .structured(let value) = result.output else { Issue.record("no output"); return }
        #expect(value["yes"] == "completed")
        #expect(value["no"] == "failed")
    }

    @Test func invalidPlanIsRejectedBeforeAnythingRuns() async throws {
        let ran = Counter()
        let child = ClosureHandler("child") { _ in ran.increment(); return .completed(nil) }
        let root = ClosureHandler("root") { context in
            _ = try await context.runChildren([
                TaskSpec(key: "a", kind: "child", title: "a", dependsOn: ["b"]),
                TaskSpec(key: "b", kind: "child", title: "b", dependsOn: ["a"]),
            ])
            return .completed(nil)
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [root, child]))
        let result = await dispatcher.run(makeRequest("root"), policy: SessionPolicy())
        #expect(result.failures.first?.code == .invalidInput)
        #expect(ran.current == 0)
    }
}

actor OrderLog {
    var entries: [String] = []
    func append(_ entry: String) { entries.append(entry) }
}

@Suite struct UnlimitedBudgetTests {
    /// Profiles bound fan-out (tasks, tool calls) but neither model generations nor time.
    @Test func profilesLimitNeitherGenerationsNorTime() {
        for profile in ExecutionProfile.allCases {
            let budget = ExecutionBudget.profile(profile)
            #expect(budget.maxGenerations == nil && budget.deadline == nil, "\(profile)")
        }
        #expect(ExecutionBudget.profile(.standard).tightened(by: .capped).maxGenerations == 2, "an explicit cap still tightens")
    }

    @Test func manyGenerationsRunWithoutACap() async throws {
        let model = FakeModel(reply: "x")
        let root = ClosureHandler("root") { context in
            for _ in 0 ..< 40 { _ = try await context.generateText(ModelRequest(templateID: "t", templateVersion: 1, instructions: "", prompt: "p")) }
            let left = await context.remainingBudget().generations
            return .completed(.text(left == .max ? "unlimited" : "\(left)"))
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [root], model: model))
        let result = await dispatcher.run(makeRequest("root"), policy: SessionPolicy())
        #expect(result.status == .completed)
        #expect(result.usage.generations == 40)
        #expect(result.output == .text("unlimited"))
    }
}

/// The model serves one generation at a time; these keep that single queue moving.
@Suite struct ModelAccessTests {
    static func request(_ id: String = "t") -> ModelRequest {
        ModelRequest(templateID: id, templateVersion: 1, instructions: "", prompt: "p")
    }

    static let quickTimeout = ExecutionBudget(maxTasks: 8, maxToolCalls: 8, generationTimeout: .milliseconds(150))

    /// A generation that never finishes is abandoned at its timeout and frees the slot for the next one.
    @Test func aStuckGenerationTimesOutAndFreesTheSlot() async throws {
        let calls = Counter()
        let model = FakeModel { _ in calls.increment() == 1 ? .hang(after: []) : .text(["ok"]) }
        let root = ClosureHandler("root") { context in
            var first = "none"
            do { _ = try await context.generateText(Self.request()) } catch let failure as TaskFailure { first = failure.code.rawValue }
            let second = try await context.generateText(Self.request())
            return .completed(.text("\(first) then \(second)"))
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [root], model: model))
        let result = await dispatcher.run(makeRequest("root"), policy: SessionPolicy(budget: Self.quickTimeout))
        #expect(result.output == .text("timeout then ok"))
    }

    /// Parallel requests queue for the one slot; a hanging one delays the others by its timeout, never forever.
    @Test func parallelRequestsDoNotDeadlockBehindAHangingOne() async throws {
        let model = FakeModel { request in request.templateID == "hang" ? .hang(after: []) : .structured(["ok": true]) }
        let child = ClosureHandler("child") { context in
            let id = (try? context.task.input.decode(String.self)) ?? "x"
            do {
                _ = try await context.generateStructured(Self.request(id), schema: .object(name: "R", properties: [.init("ok", .boolean())]))
                return .completed(.text("done"))
            } catch let failure as TaskFailure {
                return .completed(.text(failure.code.rawValue))
            }
        }
        let root = ClosureHandler("root") { context in
            let ids = ["hang", "a", "b", "c"]
            let results = try await context.runChildren(ids.map { TaskSpec(key: $0, kind: "child", title: $0, input: .string($0)) })
            return .completed(.text(ids.map { results[$0]?.value?.text ?? "?" }.joined(separator: ",")))
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [root, child], model: model))
        let result = await dispatcher.run(makeRequest("root"), policy: SessionPolicy(budget: Self.quickTimeout))
        #expect(result.output == .text("timeout,done,done,done"))
    }

    /// A busy model is asked again with backoff; the generation is charged once.
    @Test func aBusyModelIsRetriedAndChargedOnce() async throws {
        let calls = Counter()
        let model = FakeModel { _ in
            calls.increment() <= 2 ? .failure(TaskFailure(.modelBusy, "busy", recovery: .transient)) : .structured(["ok": true])
        }
        let root = ClosureHandler("root") { context in
            _ = try await context.generateStructured(Self.request(), schema: .object(name: "R", properties: [.init("ok", .boolean())]))
            return .completed(.text("answered"))
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [root], model: model))
        let result = await dispatcher.run(makeRequest("root"), policy: SessionPolicy())
        #expect(result.output == .text("answered"))
        #expect(calls.current == 3)
        #expect(result.usage.generations == 1)
    }

    /// A rate limit that says when to retry is waited out, not hammered.
    @Test func aRateLimitResetIsWaitedFor() async throws {
        let calls = Counter()
        let model = FakeModel { _ in
            calls.increment() == 1 ? .failure(TaskFailure(.modelBusy, "busy", details: ["retryAfter": "0.9"], recovery: .transient)) : .structured(["ok": true])
        }
        let root = ClosureHandler("root") { context in
            _ = try await context.generateStructured(Self.request(), schema: .object(name: "R", properties: [.init("ok", .boolean())]))
            return .completed(.text("answered"))
        }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [root], model: model))
        let started = ContinuousClock.now
        let result = await dispatcher.run(makeRequest("root"), policy: SessionPolicy())
        #expect(result.output == .text("answered"))
        #expect(ContinuousClock.now - started >= .milliseconds(900), "waited for the reset, not the 400 ms default")
    }

    @Test func budgetsSavedWithoutAGenerationTimeoutStillDecode() throws {
        var json = try JSONValue.encode(ExecutionBudget.profile(.standard))
        if case .object(var fields) = json { fields["generationTimeout"] = nil; json = .object(fields) }
        #expect(try json.decode(ExecutionBudget.self).generationTimeout == .seconds(120))
    }
}
