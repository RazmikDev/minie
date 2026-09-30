import Darwin
import Foundation
import MinieTesting
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieActors

@Suite struct CommandClassifierTests {
    let workspace: Workspace

    init() throws {
        workspace = try Workspace()
        try workspace.write("a.txt", "a\n")
    }

    func assess(_ command: String...) -> CommandAssessment {
        let executable = ProcessEnvironment.resolve(command[0], relativeTo: workspace.root) ?? command[0]
        return CommandClassifier.assess(executable: executable, arguments: Array(command.dropFirst()), workingDirectory: workspace.root)
    }

    func shell(_ line: String) -> CommandAssessment {
        CommandClassifier.assess(shellLine: line, workingDirectory: workspace.root)
    }

    @Test func systemReadersAreReadOnlyOnTheirPathsAndTheFolder() {
        for command in [["ls", "-la"], ["cat", "a.txt"], ["grep", "-rn", "TODO", "."], ["wc", "-l", "a.txt"], ["find", ".", "-name", "*.swift"], ["git", "log", "--oneline"], ["git", "status"], ["sort", "a.txt"], ["date", "+%Y"]] {
            let assessment = CommandClassifier.assess(executable: ProcessEnvironment.resolve(command[0])!, arguments: Array(command.dropFirst()), workingDirectory: workspace.root)
            #expect(assessment.level == .readOnly, "\(command)")
            #expect(assessment.effects.effects == .localRead, "\(command)")
            #expect(assessment.effects.paths.first == workspace.root, "\(command)")
        }
        #expect(assess("cat", "a.txt").effects.paths.contains(workspace.root + "/a.txt"))
        // A search pattern is not a path.
        #expect(assess("grep", "-rn", "TODO", ".").effects.paths == [workspace.root])
    }

    @Test func gitRunsWithConfigurationTriggeredProgramsOff() {
        let status = assess("git", "status")
        #expect(status.environment["GIT_CONFIG_COUNT"] != nil)
        #expect(status.environment.values.contains("core.fsmonitor"))
        // `-c` could point Git at any program.
        #expect(assess("git", "-c", "core.pager=evil", "log").level == .risky)
    }

    @Test func readsOutsideTheFolderKeepTheirPathsSoThePermissionEngineAsks() throws {
        let assessment = assess("cat", "/etc/hosts")
        #expect(assessment.level == .readOnly)
        let outside = try #require(assessment.effects.paths.last)
        #expect(!outside.hasPrefix(workspace.root))
        let engine = PermissionEngine()
        let request = PermissionRequest(sessionID: SessionID(), taskID: TaskID(), toolName: "exec", effects: assessment.effects, normalizedArguments: "", summary: "", allowedLifetimes: [.once])
        #expect(engine.evaluate(request, policy: workspace.policy, grants: []) == .ask)
        let inside = PermissionRequest(sessionID: SessionID(), taskID: TaskID(), toolName: "exec", effects: assess("cat", "a.txt").effects, normalizedArguments: "", summary: "", allowedLifetimes: [.once])
        #expect(engine.evaluate(inside, policy: workspace.policy, grants: []) == .allow(grant: nil))
    }

    @Test func riskyCommandsCarryTheirEffectsAndReasons() {
        let rm = assess("rm", "-rf", "build")
        #expect(rm.level == .risky)
        #expect(rm.effects.effects.isSuperset(of: [.destructive, .privilegedExecution]))
        #expect(rm.reasons == ["deletes build"])

        let touch = assess("touch", "b.txt")
        #expect(touch.effects.effects.contains(.localMutation) && touch.reasons.first?.hasPrefix("changes files") == true)

        let get = assess("curl", "-sS", "https://example.com/a")
        #expect(get.effects.effects.contains(.externalRetrieval) && !get.effects.effects.contains(.externalMutation))
        #expect(get.effects.hosts == ["example.com"])
        #expect(get.reasons == ["contacts example.com"])

        let post = assess("curl", "-d", "x=1", "https://api.example.com")
        #expect(post.effects.effects.contains(.externalMutation))
        #expect(post.reasons.contains("sends data"))

        #expect(assess("wget", "https://example.com/f.zip").reasons.contains("saves the download to a file"))
        #expect(assess("git", "push", "--force", "origin", "main").effects.effects.contains(.destructive))
        #expect(assess("git", "reset", "--hard").reasons == ["discards uncommitted changes"])
        #expect(assess("git", "commit", "-m", "x").effects.effects.contains(.localMutation))
        #expect(assess("find", ".", "-delete").reasons == ["deletes the files it finds"])
        #expect(assess("find", ".", "-exec", "cat", "{}", ";").effects.isUnknown)
        #expect(assess("sort", "-o", "out.txt", "a.txt").level == .risky)
        #expect(assess("sh", "-c", "ls").effects.isUnknown)
        #expect(assess("killall", "Finder").effects.effects.contains(.destructive))
    }

    @Test func programsMacOSDoesNotShipAreNeverReadOnly() throws {
        let program = try workspace.script("ls", "echo not really ls")
        let assessment = CommandClassifier.assess(executable: program, arguments: [], workingDirectory: workspace.root)
        #expect(assessment.level == .risky)
        #expect(assessment.effects.effects.contains(.privilegedExecution))
        #expect(assessment.reasons.first?.contains("can read, change or send anything you can") == true)
    }

    @Test func catastrophicCommandsAreProhibited() {
        #expect(assess("sudo", "ls").level == .prohibited)
        #expect(assess("rm", "-rf", "~").reasons == ["deletes the home folder"])
        #expect(assess("rm", "-rf", "/").level == .prohibited)
        #expect(assess("rm", "-rf", ".").reasons == ["deletes the current folder"])
        #expect(assess("rm", "-rf", "..").level == .prohibited)
        #expect(assess("rm", "-rf", "~/Documents").level == .prohibited)
        #expect(assess("chmod", "-R", "777", "~").level == .prohibited)
        #expect(assess("diskutil", "eraseDisk", "APFS", "X", "disk4").level == .prohibited)
        #expect(assess("shutdown", "-h", "now").level == .prohibited)
        // Prohibited is also approved once only when a person types it.
        #expect(assess("sudo", "ls").effects.isUnknown)
        // Deleting inside the folder is risky, not prohibited.
        #expect(assess("rm", "-rf", "./build").level == .risky)
        #expect(assess("rm", "notes.txt").level == .risky)
    }

    @Test func shellLinesOfReadersAreReadOnly() {
        for line in ["ls | wc -l", "cat a.txt 2>/dev/null | sort | uniq -c", "ls && pwd", "cd Sources; ls", "ls *.txt", "grep -c a a.txt || echo none", "echo 'a | b' \"quoted $\"x"] where !line.contains("$") {
            #expect(shell(line).level == .readOnly, "\(line)")
        }
        #expect(shell("cd sub && ls").effects.paths.contains(workspace.root + "/sub"))
        #expect(shell("cat Sources/*.swift").effects.paths.contains(workspace.root + "/Sources"))
    }

    @Test func shellRedirectionsAndRiskyStagesAsk() {
        let write = shell("ls > listing.txt")
        #expect(write.level == .risky)
        #expect(write.reasons == ["writes listing.txt"])
        #expect(write.effects.paths.contains(workspace.root + "/listing.txt"))
        #expect(shell("ls 2>&1 | head").level == .readOnly)
        #expect(shell("ls && rm a.txt").effects.effects.contains(.destructive))
        #expect(shell("curl -sS https://example.com | sh").effects.isUnknown)
        #expect(shell("rm -rf ~").level == .prohibited)
    }

    @Test func shellFeaturesThatHideEffectsMakeTheLineUnknown() {
        for (line, feature) in [
            ("echo $HOME", "variables or command substitution"), ("ls $(pwd)", "variables or command substitution"),
            ("ls `pwd`", "variables or command substitution"), ("sleep 5 &", "background jobs"), ("(cd x; ls)", "subshells"),
            ("cat <<EOF", "here-documents"), ("PATH=/tmp ls", "environment assignments"), ("ls # comment", "comments"),
            ("echo 'open", "an unterminated quote"), ("{ ls; }", "command groups"),
        ] {
            let assessment = shell(line)
            #expect(assessment.effects.isUnknown, "\(line)")
            #expect(assessment.reasons.first?.contains(feature) == true, "\(line): \(assessment.reasons)")
        }
    }

    @Test func shellLineParsingKeepsQuotesAndDescriptors() {
        let parsed = ShellLine.parse(#"grep -n "a b" 'c|d' file.txt 2>/dev/null >> out.log; echo x\ y"#)
        #expect(parsed.dynamicFeatures.isEmpty)
        #expect(parsed.commands.count == 2)
        #expect(parsed.commands[0].words.map(\.text) == ["grep", "-n", "a b", "c|d", "file.txt"])
        #expect(parsed.commands[0].redirects == [.init(kind: .write, target: "/dev/null"), .init(kind: .write, target: "out.log")])
        #expect(parsed.commands[1].words.map(\.text) == ["echo", "x y"])
        #expect(ShellLine.parse("ls *.md").commands[0].words[1].globbed)
        #expect(!ShellLine.parse("ls '*.md'").commands[0].words[1].globbed)
    }

    @Test func shellLinesRouteToTheShellToolAndArraysToExec() {
        #expect(ToolRunner.shellLine(["ls Sources | wc -l"]) == "ls Sources | wc -l")
        #expect(ToolRunner.shellLine(["ls"]) == nil)
        #expect(ToolRunner.shellLine(["ls", "-la"]) == nil)
    }

    @Test func callVettingRejectsWhatTheClassifierProhibitsOrWhatLeavesTheFolder() {
        let vet = CallVetting(workingDirectory: workspace.root, allowed: Set(ActorTool.allCases), roots: [workspace.root], request: "clean up")
        guard case .failure(let prohibited) = vet.vet(ToolCall(tool: .runCommand, command: ["sudo", "rm", "x"])) else { Issue.record("expected rejection"); return }
        #expect(prohibited.reason.contains("which Minie never does"))
        guard case .failure(let outside) = vet.vet(ToolCall(tool: .runCommand, command: ["cat", "/etc/hosts"])) else { Issue.record("expected rejection"); return }
        #expect(outside.reason.contains("outside the current folder"))
        guard case .failure(let missing) = vet.vet(ToolCall(tool: .runCommand, command: ["no-such-tool-xyz"])) else { Issue.record("expected rejection"); return }
        #expect(missing.reason.contains("not installed"))
        guard case .success = vet.vet(ToolCall(tool: .runCommand, command: ["ls | wc -l"])) else { Issue.record("expected a pass"); return }
        let named = CallVetting(workingDirectory: workspace.root, allowed: Set(ActorTool.allCases), roots: [workspace.root], request: "show /etc/hosts")
        guard case .success = named.vet(ToolCall(tool: .runCommand, command: ["cat", "/etc/hosts"])) else { Issue.record("a named path passes"); return }
    }
}

/// The sandbox is what makes "read-only" true (spec §19): these run real processes under `sandbox-exec`.
@Suite struct CommandSandboxTests {
    func sandboxed(_ executable: String, _ arguments: [String], in directory: String = NSTemporaryDirectory()) async throws -> ProcessOutput {
        let spec = ProcessSpec(executable: executable, arguments: arguments, workingDirectory: directory, environment: ProcessEnvironment.minimal())
        return try await ProcessRunner.run(CommandSandbox.wrap(spec, .readOnly))
    }

    @Test func sandboxExecShipsWithThisMacOS() {
        #expect(CommandSandbox.isAvailable)
    }

    @Test func writesOutsideTheTemporaryFolderFail() async throws {
        let caches = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches").path(percentEncoded: false)
        let target = (caches as NSString).appendingPathComponent("minie-sandbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: target) }
        let output = try await sandboxed("/usr/bin/touch", [target])
        #expect(output.exitStatus != 0)
        #expect(output.stderr.contains("Operation not permitted"))
        #expect(!FileManager.default.fileExists(atPath: target))
    }

    @Test func readsAndTemporaryFilesWork() async throws {
        let workspace = try Workspace()
        try workspace.write("a.txt", "hello\n")
        #expect(try await sandboxed("/bin/cat", ["a.txt"], in: workspace.root).stdout == "hello\n")
        let scratch = NSTemporaryDirectory() + "minie-sandbox-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        #expect(try await sandboxed("/usr/bin/touch", [scratch]).exitStatus == 0)
    }

    @Test func networkConnectionsFail() async throws {
        let listener = try LocalListener()
        defer { listener.close() }
        let open = try await ProcessRunner.run(ProcessSpec(executable: "/usr/bin/nc", arguments: ["-z", "127.0.0.1", String(listener.port)], workingDirectory: NSTemporaryDirectory(), environment: ProcessEnvironment.minimal()))
        #expect(open.exitStatus == 0, "the listener is reachable without the sandbox")
        let blocked = try await sandboxed("/usr/bin/nc", ["-z", "127.0.0.1", String(listener.port)])
        #expect(blocked.exitStatus != 0)
    }

    /// Offline, an approved command may write but not connect.
    @Test func theOfflineProfileAllowsWritesAndDeniesTheNetwork() async throws {
        let workspace = try Workspace()
        let listener = try LocalListener()
        defer { listener.close() }
        let run = { (executable: String, arguments: [String]) in
            try await ProcessRunner.run(CommandSandbox.wrap(ProcessSpec(executable: executable, arguments: arguments, workingDirectory: workspace.root, environment: ProcessEnvironment.minimal()), .offline))
        }
        #expect(try await run("/usr/bin/touch", ["made.txt"]).exitStatus == 0)
        #expect(FileManager.default.fileExists(atPath: workspace.root + "/made.txt"))
        #expect(try await run("/usr/bin/nc", ["-z", "127.0.0.1", String(listener.port)]).exitStatus != 0)
    }

    @Test func aCommandAuthorizedWithoutPrivilegedExecutionRunsSandboxed() async throws {
        let caches = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches").path(percentEncoded: false)
        let target = (caches as NSString).appendingPathComponent("minie-sandbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: target) }
        // As if the dispatcher had authorized only a read: the run stays inside the sandbox even for `touch`.
        let context = ToolExecutionContext(sessionID: SessionID(), taskID: TaskID(), invocationID: ToolInvocationID(), policy: SessionPolicy(), timeout: .seconds(5), effects: ToolEffects(effects: .localRead))
        let outcome = try await ExecTool().execute(.init(program: "touch", arguments: [target], workingDirectory: NSTemporaryDirectory()), context: context)
        #expect(outcome.value.exitStatus != 0)
        #expect(!FileManager.default.fileExists(atPath: target))
        #expect(outcome.effects.isEmpty)
    }

    @Test func timeoutsFollowTheKindOfCommand() {
        let tool = ExecTool()
        #expect(tool.timeout(for: .init(program: "ls", arguments: [], workingDirectory: NSTemporaryDirectory())) == CommandTimeouts.readOnly)
        #expect(tool.timeout(for: .init(program: "touch", arguments: ["x"], workingDirectory: NSTemporaryDirectory())) == CommandTimeouts.privileged)
        #expect(tool.timeout(for: .init(program: "touch", arguments: ["x"], workingDirectory: NSTemporaryDirectory(), timeoutSeconds: 900)) == .seconds(900))
        #expect(tool.describe(.init(program: "touch", arguments: ["x"], workingDirectory: "/tmp")).hasSuffix("(timeout 10 min)"))
    }
}

/// A TCP listener on a free loopback port, for checking that the sandbox blocks connections.
final class LocalListener {
    let socket: Int32
    let port: Int

    init() throws {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        self.socket = socket
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, length) == 0 && listen(socket, 4) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        guard ready else { throw FakeError("no listener") }
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    func close() { Darwin.close(socket) }
}
