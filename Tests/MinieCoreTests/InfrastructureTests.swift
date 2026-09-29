import Foundation
import MinieTesting
import Testing
@testable import MinieCore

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
