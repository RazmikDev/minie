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
        let allowed: Set<String> = ["Foundation", "Synchronization", "CryptoKit", "Darwin"]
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
