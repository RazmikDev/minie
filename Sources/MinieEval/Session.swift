import Foundation
import Synchronization

/// Runs a command as a person would: in a terminal of its own, so approvals are real prompts on `/dev/tty`.
/// `/usr/bin/script` provides the pseudo-terminal, and every `[N] no:` prompt is answered with `answer`.
enum PseudoTerminal {
    static let promptMarker = "[N] no: "

    /// Runs `command` in `directory` and returns its exit status and everything it wrote to its terminal.
    /// `output` sees the terminal's text as it arrives; each answer waits `pause` first, as a person would.
    static func run(
        _ command: [String],
        in directory: String? = nil,
        environment: [String: String] = [:],
        answer: String,
        pause: Duration = .zero,
        timeout: Duration? = nil,
        output: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> (status: Int32, transcript: String, prompts: Int, timedOut: Bool) {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/script")
        process.arguments = ["-q", "/dev/null"] + command
        if let directory { process.currentDirectoryURL = URL(filePath: directory) }
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let input = Pipe()
        let terminal = Pipe()
        process.standardInput = input
        process.standardOutput = terminal
        process.standardError = terminal

        let reply = Data((answer + "\n").utf8)
        let state = Mutex((transcript: "", answered: 0))
        terminal.fileHandleForReading.readabilityHandler = { handle in
            let chunk = String(decoding: handle.availableData, as: UTF8.self)
            output(chunk)
            let pending = state.withLock { state -> Int in
                state.transcript += chunk
                let asked = state.transcript.components(separatedBy: promptMarker).count - 1
                defer { state.answered = asked }
                return asked - state.answered
            }
            guard pending > 0 else { return }
            Task {
                try? await Task.sleep(for: pause)
                for _ in 0 ..< pending { input.fileHandleForWriting.write(reply) }
            }
        }

        let start = ContinuousClock.now
        try process.run()
        var timedOut = false
        while process.isRunning {
            if let timeout, ContinuousClock.now - start > timeout {
                timedOut = true
                process.terminate()
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        process.waitUntilExit()
        terminal.fileHandleForReading.readabilityHandler = nil
        let (transcript, prompts) = state.withLock { ($0.transcript, $0.answered) }
        return (process.terminationStatus, transcript, prompts, timedOut)
    }
}

/// One evaluation run of a scenario: its folder, `minie --format json` in a pseudo-terminal, and the outcome.
enum Session {
    static func run(_ scenario: Scenario, minie: String, model: String?, timeout: Duration) async throws -> Outcome {
        let fixture = try Fixture.create(name: scenario.name)
        try scenario.fixture(fixture)
        // Outside the folder, so minie never sees it.
        let result = fixture.root + "/../\(URL(filePath: fixture.root).lastPathComponent).json"

        let start = ContinuousClock.now
        // sh sends minie's stdout (the JSON result) to a file; its terminal, where prompts appear, is the pty.
        let flags = model.map { ["--model", $0] } ?? []
        let run = try await PseudoTerminal.run(
            ["/bin/sh", "-c", "exec \"$0\" \"$@\" > \"$MINIE_EVAL_RESULT\"", minie, "--format", "json"] + flags + scenario.options + [scenario.request],
            in: fixture.root,
            environment: ["MINIE_EVAL_RESULT": result, "NO_COLOR": "1"],
            answer: scenario.approvalAnswer,
            timeout: timeout
        )
        let elapsed = ContinuousClock.now - start

        let json = (try? Data(contentsOf: URL(filePath: result))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let value = (json["output"] as? [String: Any])?["value"] as? [String: Any]
        let sources = (json["sources"] as? [[String: Any]] ?? []).filter { $0["kind"] as? String == "file" }.compactMap { $0["identity"] as? String }
        try? FileManager.default.removeItem(atPath: result)
        return Outcome(
            folder: fixture.root,
            exitCode: run.status,
            status: json["status"] as? String ?? (run.timedOut ? "timed out" : "no result"),
            reply: value?["reply"] as? String ?? "",
            fileSources: sources.map { $0.hasPrefix(fixture.root + "/") ? String($0.dropFirst(fixture.root.count + 1)) : $0 },
            prompts: run.prompts,
            transcript: run.transcript,
            seconds: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        )
    }
}
