import Foundation
import Synchronization

/// Runs `minie` as a person would: in a terminal of its own, so approvals are real prompts on `/dev/tty`.
/// `/usr/bin/script` provides the pseudo-terminal; the JSON result goes to a file, and every `[N] no:` prompt is
/// answered as the scenario says.
enum Session {
    static let promptMarker = "[N] no: "

    static func run(_ scenario: Scenario, minie: String, timeout: Duration) async throws -> Outcome {
        let fixture = try Fixture.create(name: scenario.name)
        try scenario.fixture(fixture)
        let result = fixture.root + "/../\(URL(filePath: fixture.root).lastPathComponent).json"

        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/script")
        // sh sends minie's stdout (the JSON result) to a file; its terminal, where prompts appear, is the pty.
        process.arguments = ["-q", "/dev/null", "/bin/sh", "-c", "exec \"$0\" \"$@\" > \"$MINIE_EVAL_RESULT\"", minie, "--format", "json"]
            + scenario.options + [scenario.request]
        process.currentDirectoryURL = URL(filePath: fixture.root)
        var environment = ProcessInfo.processInfo.environment
        environment["MINIE_EVAL_RESULT"] = result
        environment["NO_COLOR"] = "1"
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output

        let answer = Data((scenario.deny ? "n\n" : "y\n").utf8)
        let state = Mutex((transcript: "", answered: 0))
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = String(decoding: handle.availableData, as: UTF8.self)
            let pending = state.withLock { state -> Int in
                state.transcript += chunk
                let asked = state.transcript.components(separatedBy: promptMarker).count - 1
                defer { state.answered = asked }
                return asked - state.answered
            }
            for _ in 0 ..< max(0, pending) { input.fileHandleForWriting.write(answer) }
        }

        let start = ContinuousClock.now
        try process.run()
        while process.isRunning {
            if ContinuousClock.now - start > timeout {
                process.terminate()
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        process.waitUntilExit()
        output.fileHandleForReading.readabilityHandler = nil
        let elapsed = ContinuousClock.now - start

        let json = (try? Data(contentsOf: URL(filePath: result))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let value = (json["output"] as? [String: Any])?["value"] as? [String: Any]
        let sources = (json["sources"] as? [[String: Any]] ?? []).filter { $0["kind"] as? String == "file" }.compactMap { $0["identity"] as? String }
        let (transcript, prompts) = state.withLock { ($0.transcript, $0.answered) }
        return Outcome(
            folder: fixture.root,
            exitCode: process.terminationStatus,
            status: json["status"] as? String ?? (ContinuousClock.now - start > timeout ? "timed out" : "no result"),
            reply: value?["reply"] as? String ?? "",
            fileSources: sources.map { $0.hasPrefix(fixture.root + "/") ? String($0.dropFirst(fixture.root.count + 1)) : $0 },
            prompts: prompts,
            transcript: transcript,
            seconds: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        )
    }
}
