import Darwin
import Foundation
import MinieTesting
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieWorkflows

@Suite struct ProcessRunnerTests {
    func spec(_ program: String, _ arguments: [String], in directory: String = NSTemporaryDirectory(), limit: Int = 1 << 20, environment: [String: String] = [:]) -> ProcessSpec {
        ProcessSpec(executable: program, arguments: arguments, workingDirectory: directory, environment: ProcessEnvironment.minimal(adding: environment), captureLimit: limit)
    }

    @Test func capturesExitStatusAndBothStreams() async throws {
        let output = try await ProcessRunner.run(spec("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"]))
        #expect(output.exitStatus == 3)
        #expect(output.stdout == "out\n")
        #expect(output.stderr == "err\n")
    }

    @Test func boundsCaptureAndCountsDiscardedBytes() async throws {
        let output = try await ProcessRunner.run(spec("/bin/sh", ["-c", "yes minie | head -c 100000"], limit: 1000))
        #expect(output.stdout.utf8.count == 1000)
        #expect(output.stdoutBytes == 100_000)
        #expect(output.stdoutTruncated)
    }

    @Test func childDoesNotInheritUnrelatedEnvironment() async throws {
        setenv("MINIE_TEST_SECRET", "hunter2", 1)
        let output = try await ProcessRunner.run(spec("/usr/bin/env", []))
        #expect(!output.stdout.contains("MINIE_TEST_SECRET"))
        #expect(output.stdout.contains("PATH="))
    }

    /// A07 (process part): cancellation terminates the owned process group, including grandchildren.
    @Test func cancellationTerminatesTheWholeProcessGroup() async throws {
        let marker = NSTemporaryDirectory() + "minie-pid-\(UUID().uuidString)"
        let run = Task {
            try await ProcessRunner.run(spec("/bin/sh", ["-c", "sleep 30 & echo $! > \(marker); wait"]))
        }
        var grandchild: pid_t = 0
        for _ in 0 ..< 200 {
            if let text = try? String(contentsOfFile: marker, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                grandchild = pid
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(grandchild > 0)
        let start = ContinuousClock.now
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        // SIGTERM must be honored promptly; SIGKILL after the 2 s grace period is only a fallback.
        #expect(ContinuousClock.now - start < .milliseconds(500))
        try await Task.sleep(for: .milliseconds(100))
        #expect(kill(grandchild, 0) != 0, "grandchild \(grandchild) should be gone")
    }
}

/// A throwaway Git repository with one commit, one staged change, one unstaged change and one untracked file.
struct TemporaryRepository {
    let workspace: Workspace

    init() async throws {
        workspace = try Workspace()
        try await git("init", "-q", "-b", "main")
        try workspace.write("a.swift", "let a = 1\n")
        try workspace.write("b.swift", "let b = 1\n")
        try await git("add", ".")
        try await git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init")
        try workspace.write("a.swift", "let a = 2\n")
        try await git("add", "a.swift")
        try workspace.write("b.swift", "let b = 2 // UNSTAGED\n")
        try workspace.write("new.swift", "SECRET_UNTRACKED_CONTENT\n")
    }

    func git(_ arguments: String...) async throws {
        let output = try await ProcessRunner.run(ProcessSpec(
            executable: "/usr/bin/git", arguments: arguments, workingDirectory: workspace.root,
            environment: ProcessEnvironment.minimal(adding: ["GIT_CONFIG_GLOBAL": "/dev/null"])
        ))
        guard output.succeeded else { throw FakeError("git \(arguments) failed: \(output.stderr)") }
    }
}

@Suite(.enabled(if: ProcessEnvironment.resolve("git") != nil)) struct GitTests {
    @Test func statusDistinguishesStagedUnstagedAndUntracked() async throws {
        let repository = try await TemporaryRepository()
        let result = await run(WorkflowKind.gitStatus, input: ["directory": .string(repository.workspace.root)], policy: repository.workspace.policy)
        #expect(result.status == .completed)
        let text = try #require(result.output?.text)
        #expect(text.contains("on main"))
        #expect(text.contains("staged:\n  M a.swift"))
        #expect(text.contains("unstaged:\n  M b.swift"))
        #expect(text.contains("untracked (not read):\n  new.swift"))
        #expect(result.sources.first?.kind == .git)
        #expect(result.sources.first?.revision?.count == 40)
    }

    @Test func reviewKeepsStagedAndUnstagedSeparateAndNeverReadsUntracked() async throws {
        let repository = try await TemporaryRepository()
        let model = FakeModel { request in .text(["looks fine"]) }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model))
        let request = SessionRequest(text: "review", rootKind: WorkflowKind.review, interface: .test, workingDirectory: repository.workspace.root)
        let result = await dispatcher.run(request, policy: repository.workspace.policy)
        #expect(result.status == .completed)
        let prompts = model.requests.map(\.prompt)
        #expect(prompts.count == 2)
        let staged = try #require(prompts.first { $0.contains("staged changes") && !$0.contains("unstaged") })
        let unstaged = try #require(prompts.first { $0.contains("unstaged changes") })
        #expect(staged.contains("let a = 2") && !staged.contains("UNSTAGED"))
        #expect(unstaged.contains("UNSTAGED") && !unstaged.contains("let a = 2"))
        #expect(!prompts.joined().contains("SECRET_UNTRACKED_CONTENT"))
        #expect(result.output?.text?.contains("## Untracked files (not read)\n- new.swift") == true)
        // Review never modifies the repository.
        #expect(try repository.workspace.read("b.swift") == "let b = 2 // UNSTAGED\n")
    }

    @Test func notARepositoryIsInvalidInput() async throws {
        let workspace = try Workspace()
        let result = await run(WorkflowKind.gitStatus, input: ["directory": .string(workspace.root)], policy: workspace.policy)
        #expect(result.failures.first?.code == .invalidInput)
    }
}

@Suite struct ExecTests {
    @Test func approvedExecStreamsOutputAndRecordsUnknownEffects() async throws {
        let workspace = try Workspace()
        let greet = try workspace.script("greet", "echo \"$@\"")
        let prompter = ScriptedPrompter([.allow(.once)])
        let recorder = EventRecorder()
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), prompter: prompter))
        let input = try JSONValue.encode(ExecTool.Arguments(program: greet, arguments: ["hello", "minie"], workingDirectory: workspace.root))
        let result = await dispatcher.run(SessionRequest(text: "exec", rootKind: WorkflowKind.exec, input: input, interface: .test), policy: workspace.policy, sink: recorder)
        #expect(result.status == .completed)
        let request = try #require(prompter.requests.first)
        #expect(request.normalizedArguments.hasPrefix("\(greet) hello minie in "))
        #expect(request.effects.reasons.contains { $0.contains("can read, change or send anything") })
        #expect(request.allowedLifetimes == [.once, .session], "arbitrary execution must never offer 'always'")
        #expect(result.effects.first?.outcome == .unknown)
        let streamed = await recorder.events.compactMap { event -> String? in
            if case .toolOutput(_, .stdout, let text) = event.payload { return text }
            return nil
        }
        #expect(streamed.joined() == "hello minie\n")
    }

    @Test func nonzeroChildExitIsAFailureWithTheChildStatus() async throws {
        let workspace = try Workspace()
        let input = try JSONValue.encode(ExecTool.Arguments(program: "false", arguments: [], workingDirectory: workspace.root))
        let result = await run(WorkflowKind.exec, input: input, policy: workspace.policy, prompter: ScriptedPrompter([.allow(.once)]))
        #expect(result.status == .failed)
        #expect(result.failures.first?.code == .toolExecutionFailed)
        #expect(result.failures.first?.details["childExitStatus"] == "1")
    }

    /// A11: offline + read-only + thorough — typed reads and sandboxed read-only commands work; unconfined
    /// execution cannot bypass either restriction.
    @Test func strictModesBlockUnconfinedExecButAllowSandboxedReads() async throws {
        let workspace = try Workspace()
        try workspace.write("a.txt", "x\n")
        var policy = SessionPolicy(profile: .thorough, offline: true, readOnly: true, workspaceRoots: [workspace.root])
        policy.interactive = true
        let prompter = ScriptedPrompter([.allow(.once), .allow(.once)])
        let exec = await run(WorkflowKind.exec, input: try JSONValue.encode(ExecTool.Arguments(program: "touch", arguments: ["b.txt"], workingDirectory: workspace.root)), policy: policy, prompter: prompter)
        #expect(exec.failures.first?.code == .permissionDenied)
        #expect(prompter.requests.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: workspace.root + "/b.txt"))
        let cat = await run(WorkflowKind.exec, input: try JSONValue.encode(ExecTool.Arguments(program: "cat", arguments: ["a.txt"], workingDirectory: workspace.root)), policy: policy, prompter: prompter)
        #expect(cat.status == .completed)
        #expect(prompter.requests.isEmpty)
        let listing = await run(WorkflowKind.listFiles, input: try JSONValue.encode(ListDirectoryTool.Arguments(path: workspace.root)), policy: policy)
        #expect(listing.status == .completed)
    }

    @Test func readOnlyCommandsRunSandboxedWithoutAsking() async throws {
        let workspace = try Workspace()
        try workspace.write("a.txt", "one\ntwo\n")
        let prompter = ScriptedPrompter([])
        let recorder = EventRecorder()
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), prompter: prompter))
        let input = try JSONValue.encode(ShellTool.Arguments(line: "cat a.txt | wc -l", workingDirectory: workspace.root))
        let result = await dispatcher.run(SessionRequest(text: "shell", rootKind: WorkflowKind.shell, input: input, interface: .test), policy: workspace.policy, sink: recorder)
        #expect(result.status == .completed)
        #expect(prompter.requests.isEmpty)
        #expect(result.effects.isEmpty, "a sandboxed command cannot have changed anything")
        let streamed = await recorder.events.compactMap { event -> String? in
            if case .toolOutput(_, .stdout, let text) = event.payload { return text }
            return nil
        }
        #expect(streamed.joined().trimmingCharacters(in: .whitespaces) == "2\n")
    }

    @Test func aShellLineThatWritesAsksWithTheReason() async throws {
        let workspace = try Workspace()
        let prompter = ScriptedPrompter([.allow(.once)])
        let input = try JSONValue.encode(ShellTool.Arguments(line: "echo hi > out.txt", workingDirectory: workspace.root))
        let result = await run(WorkflowKind.shell, input: input, policy: workspace.policy, prompter: prompter)
        #expect(result.status == .completed)
        let request = try #require(prompter.requests.first)
        #expect(request.toolName == "shell")
        #expect(request.effects.reasons == ["writes out.txt"])
        #expect(request.effects.effects.contains(.localMutation))
        #expect(try workspace.read("out.txt") == "hi\n")
    }

    @Test func unknownProgramIsInvalidInput() async throws {
        let workspace = try Workspace()
        let input = try JSONValue.encode(ExecTool.Arguments(program: "definitely-not-a-program-xyz", arguments: [], workingDirectory: workspace.root))
        let result = await run(WorkflowKind.exec, input: input, policy: workspace.policy)
        #expect(result.failures.first?.code == .invalidInput)
    }
}
