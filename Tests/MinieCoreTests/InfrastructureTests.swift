import Foundation
import MinieTesting
import Testing
@testable import MinieCore

@Suite struct EventChannelTests {
    func event(_ sequence: UInt64, _ payload: EventPayload, task: TaskID? = nil) -> SessionEvent {
        SessionEvent(sessionID: SessionID(), sequence: sequence, taskID: task, payload: payload)
    }

    @Test func coalescesConsecutiveProgressForTheSameTask() async {
        let channel = EventChannel(capacity: 8)
        let task = TaskID()
        await channel.send(event(1, .progress(message: "1"), task: task))
        await channel.send(event(2, .progress(message: "2"), task: task))
        await channel.send(event(3, .progress(message: "3"), task: task))
        await channel.send(event(4, .warning(warning: TaskWarning("w", "x"))))
        await channel.finish()
        var received: [UInt64] = []
        for await event in channel { received.append(event.sequence) }
        #expect(received == [3, 4])
    }

    @Test func keepsEveryThoughtDecisionAndGeneration() async {
        let channel = EventChannel(capacity: 8)
        let task = TaskID()
        await channel.send(event(1, .progress(message: "thought", kind: .thought), task: task))
        await channel.send(event(2, .progress(message: "Thinker → tools", kind: .decision), task: task))
        await channel.send(event(3, .generation(purpose: "think.decide", queued: 0, seconds: 1, failure: nil), task: task))
        await channel.send(event(4, .progress(message: "Listing .", kind: .tool), task: task))
        await channel.finish()
        var received: [UInt64] = []
        for await event in channel { received.append(event.sequence) }
        #expect(received == [1, 2, 3, 4], "the trace of what the actors did is never coalesced")
    }

    @Test func appliesBackpressureWithoutDroppingEvents() async {
        let channel = EventChannel(capacity: 2)
        let producer = Task {
            for sequence in 1 ... 50 as ClosedRange<UInt64> {
                await channel.send(event(sequence, .outputDelta(text: "x", provisional: true)))
            }
            await channel.finish()
        }
        var received: [UInt64] = []
        for await event in channel {
            received.append(event.sequence)
            if received.count % 7 == 0 { await Task.yield() }
        }
        await producer.value
        #expect(received == Array(1 ... 50))
    }

    @Test func detachedConsumerReleasesProducers() async {
        let channel = EventChannel(capacity: 1)
        await channel.send(event(1, .progress(message: "a")))
        let blocked = Task { await channel.send(event(2, .warning(warning: TaskWarning("w", "x")))) }
        await channel.cancel()
        await blocked.value
        var iterator = channel.makeAsyncIterator()
        #expect(await iterator.next() == nil)
    }
}

@Suite struct SlotPoolTests {
    @Test func interactiveWorkIsServedFirstButBackgroundIsNotStarved() async throws {
        let pool = SlotPool(name: "t", capacity: 1)
        try await pool.acquire(priority: .interactive)
        let order = OrderLog()
        let background = Task {
            try await pool.acquire(priority: .background)
            await order.append("bg")
            pool.release()
        }
        while pool.waitingCount < 1 { await Task.yield() }
        var interactive: [Task<Void, any Error>] = []
        for index in 0 ..< 6 {
            interactive.append(Task {
                try await pool.acquire(priority: .interactive)
                await order.append("i\(index)")
                pool.release()
            })
            while pool.waitingCount < index + 2 { await Task.yield() }
        }
        pool.release()
        try await background.value
        for task in interactive { try await task.value }
        let log = await order.entries
        let position = try #require(log.firstIndex(of: "bg"))
        #expect(position <= SlotPool.agingThreshold, "background ran at \(position): \(log)")
        #expect(log.first?.hasPrefix("i") == true)
    }

    @Test func cancelledWaiterLeavesTheQueue() async throws {
        let pool = SlotPool(name: "t", capacity: 1)
        try await pool.acquire(priority: .interactive)
        let waiter = Task { try await pool.acquire(priority: .interactive) }
        while pool.waitingCount < 1 { await Task.yield() }
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(pool.waitingCount == 0)
        pool.release()
        try await pool.acquire(priority: .interactive)
    }
}

@Suite struct SQLiteStoreTests {
    func temporaryPath() -> String {
        FileManager.default.temporaryDirectory.appending(path: "minie-test-\(UUID().uuidString).sqlite").path
    }

    @Test func migratesToCurrentSchema() throws {
        let store = try SQLiteStore(path: temporaryPath())
        #expect(try store.appliedSchemaVersion() == SQLiteStore.schemaVersion)
        // Reopening is idempotent.
        let again = try SQLiteStore(path: store.database.path)
        #expect(try again.appliedSchemaVersion() == SQLiteStore.schemaVersion)
    }

    /// A12 (store part): two processes on one file; the lease prevents concurrent edits.
    @Test func leaseBlocksSecondOwnerUntilReleasedOrExpired() throws {
        let path = temporaryPath()
        let app = try SQLiteStore(path: path, isOwnerAlive: { _ in true })
        let cli = try SQLiteStore(path: path, isOwnerAlive: { _ in true })
        let conversation = Conversation(title: "t", persistence: .saved)
        try app.saveConversation(conversation)

        try app.acquireLease(conversation.id, owner: "app")
        #expect(throws: LeaseConflict.self) { try cli.acquireLease(conversation.id, owner: "cli") }
        #expect(throws: LeaseConflict.self) {
            try cli.appendMessage(ConversationMessage(conversationID: conversation.id, sessionID: nil, role: .user, text: "x"), owner: "cli")
        }
        // Read access is still available to the second process.
        try app.appendMessage(ConversationMessage(conversationID: conversation.id, sessionID: nil, role: .user, text: "hi"), owner: "app")
        #expect(try cli.messages(in: conversation.id).map(\.text) == ["hi"])

        try app.releaseLease(conversation.id, owner: "app")
        try cli.acquireLease(conversation.id, owner: "cli")

        try cli.acquireLease(conversation.id, owner: "cli", duration: -1)
        try app.acquireLease(conversation.id, owner: "app")
    }

    @Test func leaseOfDeadOwnerIsRecovered() throws {
        let path = temporaryPath()
        let store = try SQLiteStore(path: path, isOwnerAlive: { $0 != "crashed" })
        let conversation = Conversation(title: "t", persistence: .saved)
        try store.saveConversation(conversation)
        try store.acquireLease(conversation.id, owner: "crashed", duration: 600)
        try store.acquireLease(conversation.id, owner: "me")
        #expect(try store.leaseHolder(conversation.id)?.owner == "me")
    }

    @Test func sessionResultsAreIdempotent() throws {
        let store = try SQLiteStore(path: temporaryPath())
        let id = SessionID()
        try store.recordSessionStarted(id, request: makeRequest("x"), owner: "me")
        let first = SessionResult(sessionID: id, conversationID: nil, root: .completed(.text("first")), usage: BudgetUsage(), taskCount: 1)
        let second = SessionResult(sessionID: id, conversationID: nil, root: .completed(.text("second")), usage: BudgetUsage(), taskCount: 1)
        try store.recordSessionFinished(first)
        try store.recordSessionFinished(second)
        #expect(try store.sessionResult(id)?.output == .text("first"))
    }

    @Test func interruptedSessionsAreMarkedWithoutReplay() throws {
        let store = try SQLiteStore(path: temporaryPath(), isOwnerAlive: { $0 == "alive" })
        let crashed = SessionID(), running = SessionID()
        try store.recordSessionStarted(crashed, request: makeRequest("x"), owner: "dead")
        try store.recordSessionStarted(running, request: makeRequest("x"), owner: "alive")
        #expect(try store.recoverInterruptedSessions() == [crashed])
        #expect(try store.sessionState(crashed) == "interrupted")
        #expect(try store.sessionResult(crashed)?.failures.first?.code == .interrupted)
        #expect(try store.sessionState(running) == "running")
    }

    @Test func messageQuotaIsEnforced() throws {
        let store = try SQLiteStore(path: temporaryPath(), messageLimit: 2)
        let conversation = Conversation(title: "t", persistence: .saved)
        try store.saveConversation(conversation)
        try store.acquireLease(conversation.id, owner: "me")
        for text in ["a", "b"] {
            try store.appendMessage(ConversationMessage(conversationID: conversation.id, sessionID: nil, role: .user, text: text), owner: "me")
        }
        #expect(throws: StorageQuotaExceeded.self) {
            try store.appendMessage(ConversationMessage(conversationID: conversation.id, sessionID: nil, role: .user, text: "c"), owner: "me")
        }
        #expect(try store.messages(in: conversation.id).count == 2)
    }

    @Test func persistentGrantsRoundTripAndRevoke() throws {
        let store = try SQLiteStore(path: temporaryPath())
        let grant = PermissionGrant(toolName: "http.fetch", effects: .externalRetrieval, hostScopes: ["developer.apple.com"], lifetime: .persistent)
        try store.saveGrant(grant)
        #expect(try store.persistentGrants() == [grant])
        try store.revokeGrant(grant.id)
        #expect(try store.persistentGrants().isEmpty)
    }

    @Test func dispatcherPersistsTheTerminalResult() async throws {
        let store = try SQLiteStore(path: temporaryPath())
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [ClosureHandler("echo") { _ in .completed(.text("ok")) }], sessionStore: store))
        let result = await dispatcher.run(makeRequest("echo"), policy: SessionPolicy())
        #expect(try store.sessionResult(result.sessionID) == result)
        #expect(try store.sessionState(result.sessionID) == "finished")
    }
}

@Suite struct ContentStoreTests {
    @Test func deduplicatesAndEnforcesQuota() throws {
        let store = ContentStore(quota: 10)
        let a = try store.put(Data("hello".utf8))
        let b = try store.put(Data("hello".utf8))
        #expect(a == b)
        #expect(store.usedBytes == 5)
        #expect(throws: ContentStore.QuotaExceeded.self) { try store.put(Data("world!".utf8)) }
    }
}

@Suite struct ArchitectureTests {
    /// ADR-0001: Private Cloud Compute must never be referenced by product code.
    @Test func sourcesNeverReferencePrivateCloudCompute() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appending(path: "Sources")
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains("PrivateCloudCompute") { offenders.append(url.lastPathComponent) }
        }
        #expect(offenders.isEmpty, "Cloud model referenced in: \(offenders)")
    }

    /// Core must not depend on model SDK or UI frameworks (spec §8).
    @Test func coreImportsOnlyAllowedModules() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let core = root.appending(path: "Sources/MinieCore")
        let allowed: Set<String> = ["Foundation", "SQLite3", "Synchronization", "CryptoKit", "Darwin"]
        let enumerator = try #require(FileManager.default.enumerator(at: core, includingPropertiesForKeys: nil))
        var violations: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") where line.hasPrefix("import ") {
                let module = String(line.dropFirst("import ".count)).trimmingCharacters(in: .whitespaces)
                if !allowed.contains(module) { violations.append("\(url.lastPathComponent): \(module)") }
            }
        }
        #expect(violations.isEmpty, "\(violations)")
    }
}
