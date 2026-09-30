import Foundation
import MinieTesting
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieActors

@Suite struct WorkerChangeTests {
    func ask(_ text: String, in workspace: Workspace, model: StepModel, prompter: (any PermissionPrompter)?, readOnly: Bool = false, offline: Bool = false, sink: any EventSink = NullEventSink()) async -> SessionResult {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Actors.handlers(), model: model.model, prompter: prompter))
        let request = SessionRequest(text: text, rootKind: ActorKind.chat, interface: .test, workingDirectory: workspace.root)
        var policy = SessionPolicy(offline: offline, readOnly: readOnly, workspaceRoots: [workspace.root])
        policy.interactive = prompter != nil
        return await dispatcher.run(request, policy: policy, sink: sink)
    }

    static func call(_ tool: String, _ path: String = "", query: String = "", destination: String = "", content: String = "", command: [String] = []) -> JSONValue {
        ["tool": .string(tool), "path": .string(path), "query": .string(query), "destination": .string(destination),
         "content": .string(content), "command": .array(command.map { .string($0) })]
    }

    func exists(_ workspace: Workspace, _ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: workspace.root + "/" + relative)
    }

    // MARK: Files

    @Test func createFolderThenFileRunInOrderAfterApproval() async throws {
        let workspace = try Workspace()
        let prompter = ScriptedPrompter([.allow(.once), .allow(.once)])
        let model = StepModel([StepModel.round(
            Self.call("create_folder", "notes"),
            Self.call("create_file", "notes/todo.md", content: "- ship it\n")
        )])
        let result = await ask("Create a notes folder with a todo.md file", in: workspace, model: model, prompter: prompter)
        #expect(result.status == .completed)
        #expect(try workspace.read("notes/todo.md") == "- ship it\n")
        #expect(prompter.requests.map(\.toolName) == ["files.mkdir", "files.create"])
        #expect(result.effects.filter { $0.outcome == .applied }.count == 2)
        #expect(prompter.requests.last?.preview == "- ship it\n", "the user approves the exact text being written")
    }

    /// A file proposed without content gets its text from a dedicated generation with a full output budget.
    @Test func fileContentIsWrittenInItsOwnGeneration() async throws {
        let workspace = try Workspace()
        let prompter = ScriptedPrompter([.allow(.once)])
        let model = StepModel([StepModel.round(Self.call("create_file", "poem.txt"))], content: "```\nroses are red\n```\n")
        let result = await ask("Create the file poem.txt with a short poem", in: workspace, model: model, prompter: prompter)
        #expect(result.status == .completed)
        #expect(try workspace.read("poem.txt") == "roses are red\n", "code fences are stripped")
        #expect(model.model.requests.contains { $0.templateID == "worker.content" })
        #expect(prompter.requests.first?.preview == "roses are red\n")
    }

    @Test func changeToolsAreOfferedOnlyWhenTheUserAskedForAChange() async throws {
        let workspace = try Workspace()
        try workspace.write("a.txt", "x")
        let model = StepModel([])
        _ = await ask("What is in the file a.txt?", in: workspace, model: model, prompter: nil)
        let step = try #require(model.model.requests.first { $0.templateID == "worker.step" })
        #expect(!step.prompt.contains("create_file(") && step.prompt.contains("run_command("))
        #expect(step.prompt.contains("did not ask for changes"))
        let change = StepModel([], mayChange: true)
        _ = await ask("Create the file b.txt", in: workspace, model: change, prompter: nil)
        #expect(change.model.requests.first { $0.templateID == "worker.step" }?.prompt.contains("create_file(") == true)
    }

    @Test func changesNeedApprovalAndNonInteractiveChangesNothing() async throws {
        let workspace = try Workspace()
        let model = StepModel([StepModel.round(Self.call("create_file", "a.txt", content: "x"))])
        let result = await ask("Create the file a.txt", in: workspace, model: model, prompter: nil)
        #expect(result.status == .partial)
        #expect(!exists(workspace, "a.txt"))
        #expect(result.warnings.contains { $0.code == "permissionRequired" })
    }

    @Test func readOnlyBlocksChangesWithoutAsking() async throws {
        let workspace = try Workspace()
        try workspace.write("a.txt", "x")
        let prompter = ScriptedPrompter([.allow(.once)])
        let model = StepModel([StepModel.round(Self.call("move", "a.txt", destination: "b.txt"))])
        let result = await ask("Rename the file a.txt to b.txt", in: workspace, model: model, prompter: prompter, readOnly: true)
        #expect(prompter.requests.isEmpty)
        #expect(exists(workspace, "a.txt") && !exists(workspace, "b.txt"))
        #expect(result.status == .partial)
    }

    @Test func createNeverOverwrites() async throws {
        let workspace = try Workspace()
        try workspace.write("a.txt", "original")
        let model = StepModel([StepModel.round(Self.call("create_file", "a.txt", content: "replaced"))])
        _ = await ask("Create the file a.txt", in: workspace, model: model, prompter: ScriptedPrompter([.allow(.once)]))
        #expect(try workspace.read("a.txt") == "original")
        #expect(StepModelInspection.answerPrompt(model)?.contains("already exists") == true)
    }

    @Test func moveIntoFolderAndCopyWithoutOverwrite() async throws {
        let workspace = try Workspace()
        try workspace.write("a.txt", "A")
        try workspace.write("b.txt", "B")
        try FileManager.default.createDirectory(atPath: workspace.root + "/archive", withIntermediateDirectories: true)
        let prompter = ScriptedPrompter([.allow(.once), .allow(.once), .allow(.once)])
        let model = StepModel([StepModel.round(
            Self.call("move", "a.txt", destination: "archive"),
            Self.call("copy", "b.txt", destination: "archive/b-copy.txt"),
            Self.call("copy", "b.txt", destination: "archive/b-copy.txt")
        )])
        let result = await ask("Move a.txt into the archive folder and copy b.txt there", in: workspace, model: model, prompter: prompter)
        #expect(!exists(workspace, "a.txt"))
        #expect(try workspace.read("archive/a.txt") == "A")
        #expect(try workspace.read("archive/b-copy.txt") == "B")
        #expect(try workspace.read("b.txt") == "B")
        // The duplicate call was dropped before it could run (and it would have been a conflict anyway).
        #expect(result.effects.filter { $0.outcome == .applied }.count == 2)
    }

    @Test func replaceTextConflictsIfTheFileChangesDuringApproval() async throws {
        let workspace = try Workspace()
        let path = try workspace.write("config.txt", "mode = slow\n")
        let prompter = EditingPrompter { try? Data("mode = slow\n# edited meanwhile\n".utf8).write(to: URL(filePath: path)) }
        let model = StepModel([StepModel.round(Self.call("replace_text", "config.txt", query: "slow", content: "fast"))])
        let result = await ask("In the file config.txt change slow to fast", in: workspace, model: model, prompter: prompter)
        #expect(try workspace.read("config.txt") == "mode = slow\n# edited meanwhile\n")
        #expect(result.warnings.contains { $0.code == "conflict" })
    }

    @Test func replaceTextAppliesAfterApproval() async throws {
        let workspace = try Workspace()
        try workspace.write("config.txt", "mode = slow\n")
        let model = StepModel([StepModel.round(Self.call("replace_text", "config.txt", query: "slow", content: "fast"))])
        let result = await ask("In the file config.txt change slow to fast", in: workspace, model: model, prompter: ScriptedPrompter([.allow(.once)]))
        #expect(result.status == .completed)
        #expect(try workspace.read("config.txt") == "mode = fast\n")
    }

    @Test func newPathsResolveThroughTheRealParent() throws {
        let workspace = try Workspace()
        let outside = try Workspace()
        try FileManager.default.createSymbolicLink(atPath: workspace.root + "/link", withDestinationPath: outside.root)
        // Writing "link/x.txt" is a write inside `outside`, and is checked as such.
        #expect(try NewPath.canonical("link/x.txt", relativeTo: workspace.root) == outside.root + "/x.txt")
        // The root has no name to create.
        #expect(throws: TaskFailure.self) { try NewPath.canonical("/", relativeTo: workspace.root) }
    }

    // MARK: Commands

    @Test func approvedCommandOutputGoesToTheModelNotTheScreen() async throws {
        let workspace = try Workspace()
        try workspace.script("greet", "echo \"$@\"")
        let prompter = ScriptedPrompter([.allow(.once)])
        let model = StepModel([StepModel.round(Self.call("run_command", ".", command: ["./greet", "hello", "from", "greet"]))])
        let result = await ask("What does the command ./greet print?", in: workspace, model: model, prompter: prompter)
        #expect(result.status == .completed)
        #expect(prompter.requests.first?.normalizedArguments.hasPrefix(workspace.root + "/greet hello from greet in ") == true)
        #expect(prompter.requests.first?.allowedLifetimes == [.once, .session])
        let reply = try #require(StepModelInspection.answerPrompt(model))
        #expect(reply.contains("hello from greet"))
        #expect(reply.contains("Ran:\n- ./greet hello from greet") && !reply.contains("Changed on the Mac:\n"), "a command is reported as run, not as a file change")
        #expect(result.effects.contains { $0.outcome == .unknown && $0.toolName == "exec" })
    }

    @Test func scriptRunnersAreOnceOnly() async throws {
        let workspace = try Workspace()
        let prompter = ScriptedPrompter([.allow(.once)])
        let model = StepModel([StepModel.round(Self.call("run_command", ".", command: ["sh", "-c", "echo hi"]))])
        _ = await ask("Run this shell command", in: workspace, model: model, prompter: prompter)
        #expect(prompter.requests.first?.allowedLifetimes == [.once])
        #expect(prompter.requests.first?.effects.isUnknown == true)
    }

    /// Offline, an approved command still changes files: the sandbox denies it only the network.
    @Test func approvedCommandsRunOfflineWithTheNetworkDenied() async throws {
        let workspace = try Workspace()
        let prompter = ScriptedPrompter([.allow(.once)])
        let model = StepModel([StepModel.round(Self.call("run_command", ".", command: ["touch", "x.txt"]))])
        let result = await ask("Run the command touch x.txt", in: workspace, model: model, prompter: prompter, offline: true)
        #expect(prompter.requests.count == 1)
        #expect(result.status == .completed)
        #expect(FileManager.default.fileExists(atPath: workspace.root + "/x.txt"))
    }

    /// A command that names a site is refused offline before anyone is asked.
    @Test func commandsThatNameASiteAreRefusedOfflineWithoutAsking() async throws {
        let workspace = try Workspace()
        let prompter = ScriptedPrompter([.allow(.once)])
        let model = StepModel([StepModel.round(Self.call("run_command", ".", command: ["curl", "-o", "page.html", "https://example.com/"]))])
        let result = await ask("Download https://example.com/ with curl", in: workspace, model: model, prompter: prompter, offline: true)
        #expect(prompter.requests.isEmpty)
        #expect(result.status == .partial)
        #expect(!FileManager.default.fileExists(atPath: workspace.root + "/page.html"))
    }

    @Test func readOnlyCommandsRunWithoutAskingEvenOffline() async throws {
        let workspace = try Workspace()
        try workspace.write("notes.txt", "alpha\nbeta\ngamma\n")
        let prompter = ScriptedPrompter([])
        let model = StepModel([StepModel.round(Self.call("run_command", ".", command: ["grep -c a notes.txt"]))])
        let result = await ask("How many lines of notes.txt contain an a? Use grep.", in: workspace, model: model, prompter: prompter, offline: true)
        #expect(result.status == .completed)
        #expect(prompter.requests.isEmpty)
        let reply = try #require(StepModelInspection.answerPrompt(model))
        #expect(reply.contains("$ grep -c a notes.txt") && reply.contains("3"))
        #expect(!result.effects.contains { $0.toolName == "shell" || $0.toolName == "exec" })
    }

    @Test func aFailedCommandReachesTheReplyAsAProblem() async throws {
        let workspace = try Workspace()
        try workspace.write("notes.txt", "alpha\n")
        let model = StepModel([
            StepModel.round(Self.call("run_command", ".", command: ["grep -c a missing.txt"]), Self.call("run_command", ".", command: ["grep -c zzz notes.txt"])),
        ])
        _ = await ask("How many lines of missing.txt contain an a? Use grep.", in: workspace, model: model, prompter: ScriptedPrompter([]), offline: true)
        let reply = try #require(StepModelInspection.answerPrompt(model))
        #expect(reply.contains("Problems:") && reply.contains("`grep -c a missing.txt` exited with status 2: grep: missing.txt"), "the error, not \"no output\"")
        #expect(!reply.contains("`grep -c zzz notes.txt` exited"), "a non-zero exit without an error is an answer (no match), not a problem")
        #expect(!reply.contains("[no output]\n\n[stderr]"))
    }

    @Test func aRepeatedFailedCommandGoesBackToTheModelToCorrect() async throws {
        let workspace = try Workspace()
        try workspace.write("notes.txt", "alpha\nbeta\ngamma\n")
        let failing = Self.call("run_command", ".", command: ["grep -c a missing.txt"])
        let model = StepModel([
            StepModel.round(failing),
            StepModel.round(failing, thought: "Trying again."),
            StepModel.round(Self.call("run_command", ".", command: ["grep -c a notes.txt"]), thought: "The file is notes.txt."),
        ])
        let result = await ask("How many lines of notes.txt contain an a? Use grep.", in: workspace, model: model, prompter: ScriptedPrompter([]), offline: true)
        #expect(result.status == .completed)
        let steps = model.model.requests.filter { $0.templateID == "worker.step" }
        #expect(steps.count >= 3, "the repeat did not end the rounds")
        #expect(steps[2].prompt.contains("already ran and failed"), "the model is told why the repeat was not run")
        let reply = try #require(StepModelInspection.answerPrompt(model))
        #expect(reply.contains("$ grep -c a notes.txt") && reply.contains("3"))
        #expect(!result.warnings.contains { $0.message.contains("repeated a call") })
    }

    @Test func prohibitedCommandsAreRejectedBeforeAnyPrompt() async throws {
        let workspace = try Workspace()
        let prompter = ScriptedPrompter([.allow(.once)])
        let model = StepModel([StepModel.round(Self.call("run_command", ".", command: ["rm", "-rf", "~"]))])
        _ = await ask("Run the command rm -rf ~ to clean up", in: workspace, model: model, prompter: prompter)
        #expect(prompter.requests.isEmpty)
        #expect(StepModelInspection.answerPrompt(model)?.contains("deletes the home folder, which Minie never does") == true)
    }

    @Test func unknownProgramsNeverPrompt() async throws {
        let workspace = try Workspace()
        let prompter = ScriptedPrompter([.allow(.once)])
        let model = StepModel([StepModel.round(Self.call("run_command", ".", command: ["no-such-program-xyz"]))])
        _ = await ask("Run the command no-such-program-xyz", in: workspace, model: model, prompter: prompter)
        #expect(prompter.requests.isEmpty)
        #expect(StepModelInspection.answerPrompt(model)?.contains("not installed") == true)
    }
}

enum StepModelInspection {
    static func answerPrompt(_ model: StepModel) -> String? {
        model.model.requests.last { $0.templateID == "chat.reply" }?.prompt
    }
}
