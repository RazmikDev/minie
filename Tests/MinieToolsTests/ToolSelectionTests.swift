import Foundation
import MinieTesting
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieWorkflows

@Suite struct ToolGroupTests {
    @Test func workersAreOfferedTheMatchedGroupsAndTheFileTools() {
        let offered = AgentTool.offered(for: WorkRequest(goal: "g", tools: ToolGroup.system.tools))
        #expect(offered == ToolGroup.files.tools + ToolGroup.system.tools)
        #expect(AgentTool.offered(for: WorkRequest(goal: "g", tools: ToolGroup.changes.tools)).allSatisfy { !$0.changesFiles }, "change intent still gates file changes")
        #expect(AgentTool.offered(for: WorkRequest(goal: "g")).count == AgentTool.offered(mayChange: false).count, "nothing matched: every allowed tool")
    }
}

@Suite struct CallVettingTests {
    func vetting(_ workspace: Workspace, mayChange: Bool = true, readOnly: Bool = false) -> CallVetting {
        CallVetting(workingDirectory: workspace.root, allowed: CallVetting.allowed(mayChange: mayChange, readOnly: readOnly), readOnly: readOnly)
    }

    func reason(_ result: Result<ToolCall, CallVetting.Rejection>) -> String? {
        if case .failure(let rejection) = result { return rejection.reason }
        return nil
    }

    @Test func vagueOrToolNamedSearchesAreRejected() throws {
        let workspace = try Workspace()
        let vet = vetting(workspace)
        #expect(reason(vet.vet(ToolCall(tool: .searchNames, path: ".", query: "file")))?.contains("not something to search for") == true)
        #expect(reason(vet.vet(ToolCall(tool: .searchContents, path: ".", query: "create_file"))) != nil)
        #expect(reason(vet.vet(ToolCall(tool: .searchContents, path: ".", query: "SlotPool"))) == nil)
    }

    @Test func missingPathsAndDisallowedToolsAreRejected() throws {
        let workspace = try Workspace()
        #expect(reason(vetting(workspace).vet(ToolCall(tool: .readFile, path: "Nope.swift")))?.contains("does not exist") == true)
        #expect(reason(vetting(workspace, readOnly: true).vet(ToolCall(tool: .createFolder, path: "x")))?.contains("not available") == true)
        #expect(reason(vetting(workspace, mayChange: false).vet(ToolCall(tool: .createFolder, path: "x"))) != nil)
    }

    @Test func newItemsMustBeNewAndNamed() throws {
        let workspace = try Workspace()
        try workspace.write("a.txt", "A")
        try FileManager.default.createDirectory(atPath: workspace.root + "/archive", withIntermediateDirectories: true)
        let vet = vetting(workspace)
        #expect(reason(vet.vet(ToolCall(tool: .createFile, path: "."))) != nil, "the current folder is not a new file")
        #expect(reason(vet.vet(ToolCall(tool: .createFile, path: "a.txt")))?.contains("already exists") == true)
        #expect(reason(vet.vet(ToolCall(tool: .createFile, path: "notes.md"))) == nil)
        #expect(reason(vet.vet(ToolCall(tool: .moveItem, path: "a.txt", destination: "archive"))) == nil, "moving into a folder is fine")
        #expect(reason(vet.vet(ToolCall(tool: .copyItem, path: "a.txt", destination: "a.txt")))?.contains("already exists") == true)
    }
}

@Suite struct ToolSelectionTests {
    func run(_ kind: TaskKind, _ text: String, input: some Encodable, in workspace: Workspace, model: StepModel, profile: ExecutionProfile = .standard, budget: ExecutionBudget? = nil) async -> SessionResult {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model.model))
        let request = SessionRequest(text: text, rootKind: kind, input: (try? JSONValue.encode(input)) ?? .null, interface: .test, workingDirectory: workspace.root)
        return await dispatcher.run(request, policy: SessionPolicy(profile: profile, budget: budget, workspaceRoots: [workspace.root], interactive: false))
    }

    func think(_ text: String, in workspace: Workspace, model: StepModel, budget: ExecutionBudget? = nil) async throws -> (Decision, [ModelRequest]) {
        let result = await run(WorkflowKind.think, text, input: ThinkRequest(), in: workspace, model: model, budget: budget)
        return (try #require(result.output?.decoded(Decision.self)), model.model.requests)
    }

    static func decide(_ action: String, goal: String, calls: [JSONValue], changes: Bool = false) -> JSONValue {
        ["action": .string(action), "goal": .string(goal), "changes_mac": .bool(changes), "calls": .array(calls)]
    }

    /// The selector returns names only, from one pick that sees every tool the task may use, listed in groups.
    @Test func theSelectorReturnsToolNamesFromOnePick() async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: Self.decide("tools", goal: "", calls: [StepModel.call("read_file", "README.md"), StepModel.call("run_command", ".")]))
        let result = await run(WorkflowKind.selectTools, "q", input: ToolSelectRequest(query: "show README.md and the latest commits"), in: workspace, model: model)
        #expect(result.output?.decoded(ToolSelection.self)?.tools == [.readFile, .runCommand])
        let picks = model.model.requests.filter { $0.templateID == "tools.select" }
        #expect(picks.count == 1)
        let prompt = try #require(picks.first?.prompt)
        #expect(prompt.contains("files (") && prompt.contains("commands (running a command-line program: Git") && prompt.contains("- run_command:"), "tools are listed by group")
        #expect(!prompt.contains("create_file"), "no change tools without change intent")
        let changing = StepModel([], decide: Self.decide("tools", goal: "", calls: []))
        _ = await run(WorkflowKind.selectTools, "q", input: ToolSelectRequest(query: "create notes.md", mayChange: true), in: workspace, model: changing)
        #expect(changing.model.requests.first?.prompt.contains("- create_file:") == true)
    }

    /// The thinker's calls cross the vetting gate: a vague search never reaches the chat.
    @Test func vettedOutCallsNeverReachTheChat() async throws {
        let workspace = try Workspace()
        try workspace.write("a.swift", "x\n")
        let model = StepModel([], decide: Self.decide("tools", goal: "What file types are here?", calls: [
            StepModel.call("search_file_names", ".", "file"), StepModel.call("list_directory", "."),
        ]))
        let (decision, requests) = try await think("What file type do you see?", in: workspace, model: model)
        #expect(requests.map(\.templateID) == ["think.decide", "think.calls"], "no selector and no review on the tools path")
        #expect(decision.calls.map(\.tool) == [.listDirectory])
    }

    /// The tools path runs read-only commands (Git among them) and refuses any other: nothing there may need
    /// approval.
    @Test func lookupsRunOnlyReadOnlyCommands() async throws {
        let workspace = try Workspace()
        let command: ([String]) -> JSONValue = { ["tool": "run_command", "path": ".", "query": "", "command": .array($0.map { .string($0) })] }
        let model = StepModel([], decide: Self.decide("tools", goal: "Show the latest commits", calls: [
            command(["git", "log", "-n", "5"]), command(["git", "commit", "-m", "x"]),
        ]))
        let (decision, _) = try await think("show the latest commits", in: workspace, model: model)
        #expect(decision.calls == [ToolCall(tool: .runCommand, path: ".", command: ["git", "log", "-n", "5"])])
    }

    /// Two generations pay for one reading and the reply, not for writing calls: the task goes to a worker.
    @Test func aCappedBudgetThinksOnceAndKeepsTheReply() async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: Self.decide("tools", goal: "list", calls: [StepModel.call("list_directory", ".")]))
        let (decision, requests) = try await think("list the files here", in: workspace, model: model, budget: .capped)
        #expect(requests.map(\.templateID) == ["think.decide"])
        #expect(decision.kind == .worker && decision.reason == "no lookup fits")
    }
}

@Suite struct WorkerAgentTests {
    func work(_ request: WorkRequest, in workspace: Workspace, model: StepModel) async -> SessionResult {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model.model))
        let session = SessionRequest(text: request.goal, rootKind: WorkflowKind.worker, input: (try? JSONValue.encode(request)) ?? .null, interface: .test, workingDirectory: workspace.root)
        return await dispatcher.run(session, policy: SessionPolicy(workspaceRoots: [workspace.root], interactive: false))
    }

    /// A worker asks the selector for its tools and is offered those plus the file tools.
    @Test func aWorkerIsOfferedTheToolsItsTaskNeeds() async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: ["calls": [StepModel.call("run_command", ".")]])
        _ = await work(WorkRequest(goal: "Show the latest commits"), in: workspace, model: model)
        #expect(model.model.requests.filter { $0.templateID == "tools.select" }.count == 1)
        let step = try #require(model.model.requests.first { $0.templateID == "agent.step" })
        #expect(step.prompt.contains("run_command(path, command)") && step.prompt.contains("read_file(path, query)"))
        #expect(!step.prompt.contains("current_time()"), "tools the task does not need are not offered")
    }

    /// The model may split a task with independent parts: sub-workers run in parallel, inherit the parent's tools
    /// (no second selection), and their reports are merged.
    @Test func theModelMaySplitATaskIntoSubWorkers() async throws {
        let workspace = try Workspace()
        try workspace.write("A.md", "alpha\n")
        try workspace.write("B.md", "beta\n")
        let split: JSONValue = ["thought": "Two files, two parts.", "action": "split", "calls": [], "subtasks": ["Read A.md", "Read B.md"]]
        let model = StepModel([split], decide: ["calls": [StepModel.call("read_file", "A.md")]])
        let result = await work(WorkRequest(goal: "Compare A.md and B.md"), in: workspace, model: model)
        let templates = model.model.requests.map(\.templateID)
        #expect(templates.filter { $0 == "tools.select" }.count == 1, "sub-workers inherit the selection: \(templates)")
        let steps = model.model.requests.filter { $0.templateID == "agent.step" }
        #expect(steps.first?.prompt.contains("choose split") == true, "the parent is offered a split without any wording rule")
        #expect(steps.contains { $0.prompt.contains("G Read A.md") } && steps.contains { $0.prompt.contains("G Read B.md") })
        let report = try #require(result.output?.decoded(WorkReport.self))
        #expect(report.status != .failed)
        #expect(result.taskCount >= 4, "worker, selector and two sub-workers")
    }

    /// Orientation searches skip tool names and other groups' words: a Git question does not search the files for
    /// "Git" and "run_command".
    @Test func orientationDoesNotSearchForToolVocabulary() async throws {
        let workspace = try Workspace()
        try workspace.write("notes.md", "Git is mentioned here, and run_command too.\n")
        let model = StepModel([])
        _ = await work(WorkRequest(goal: "Inspect Git status using run_command"), in: workspace, model: model)
        let step = try #require(model.model.requests.first { $0.templateID == "agent.step" })
        #expect(!step.prompt.contains("search_file_contents(., \"Git\")") && !step.prompt.contains("\"run_command\""))
    }
}

@Suite struct WorkerBoundaryTests {
    func work(_ request: WorkRequest, in workspace: Workspace, model: StepModel) async -> SessionResult {
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model.model))
        let session = SessionRequest(text: request.goal, rootKind: WorkflowKind.worker, input: (try? JSONValue.encode(request)) ?? .null, interface: .test, workingDirectory: workspace.root)
        return await dispatcher.run(session, policy: SessionPolicy(workspaceRoots: [workspace.root], interactive: false))
    }

    /// The worker's own calls cross the same gate: a rejected call is shown to the model with the reason, and the
    /// model gets another round to correct it.
    @Test func rejectedWorkerCallsAreExplainedAndCorrectable() async throws {
        let workspace = try Workspace()
        try workspace.write("Pool.swift", "final class SlotPool {}\n")
        let model = StepModel([
            StepModel.step("search_file_contents", ".", "create_file"),
            StepModel.step("search_file_contents", ".", "SlotPool"),
        ])
        let result = await work(WorkRequest(goal: "Where is SlotPool defined?"), in: workspace, model: model)
        let steps = model.model.requests.filter { $0.templateID == "agent.step" }
        #expect(steps.count >= 2)
        #expect(steps[1].prompt.contains("Not run: \"create_file\" is not something to search for"))
        let report = try #require(result.output?.decoded(WorkReport.self))
        #expect(report.problems.contains { $0.contains("create_file") })
        #expect(report.findings.contains { $0.text.contains("SlotPool") })
    }

    /// File content is written from facts only: report records ("S done") never reach the file.
    @Test func fileContentSeesFactsNotRecords() async throws {
        let workspace = try Workspace()
        let prompter = ScriptedPrompter([.allow(.once)])
        let model = StepModel([StepModel.round(AgentChangeTests.call("create_file", "notes.md"))], content: "# Notes\n")
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model.model, prompter: prompter))
        let request = WorkRequest(goal: "Create notes.md", mayChange: true)
        var policy = SessionPolicy(workspaceRoots: [workspace.root])
        policy.interactive = true
        _ = await dispatcher.run(SessionRequest(text: request.goal, rootKind: WorkflowKind.worker, input: try JSONValue.encode(request), interface: .test, workingDirectory: workspace.root), policy: policy)
        let content = try #require(model.model.requests.first { $0.templateID == "worker.content" }?.prompt)
        #expect(!content.contains("\nS ") && !content.contains("S done"))
        #expect(try workspace.read("notes.md") == "# Notes\n")
    }
}

@Suite struct BoundaryTests {
    @Test func pathsOutsideTheWorkspacePassOnlyWhenNamed() throws {
        let workspace = try Workspace()
        let parent = (workspace.root as NSString).deletingLastPathComponent
        let vet = CallVetting(workingDirectory: workspace.root, allowed: Set(AgentTool.allCases), roots: [workspace.root], request: "Tell me the size of the directory")
        guard case .failure(let rejection) = vet.vet(ToolCall(tool: .fileInfo, path: parent)) else { Issue.record("the parent folder passed"); return }
        #expect(rejection.reason.contains("outside the current folder"))
        let named = CallVetting(workingDirectory: workspace.root, allowed: Set(AgentTool.allCases), roots: [workspace.root], request: "what is in \(parent)?")
        #expect((try? named.vet(ToolCall(tool: .fileInfo, path: parent)).get()) != nil, "a path the user typed passes")
        let home = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
        let downloads = CallVetting(workingDirectory: workspace.root, allowed: Set(AgentTool.allCases), roots: [workspace.root], request: "what is in my Downloads folder?")
        #expect(downloads.isNamed((home as NSString).appendingPathComponent("Downloads")))
        #expect(!downloads.isNamed(home), "the home folder itself is not named by my Downloads")
    }

    @Test func appendTextAddsAtTheEndAfterApproval() async throws {
        let workspace = try Workspace()
        try workspace.write("NewFile.md", "# New File")
        let prompter = ScriptedPrompter([.allow(.once)])
        let model = StepModel([StepModel.round(AgentChangeTests.call("append_text", "NewFile.md", content: "Hello, world!"))])
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model.model, prompter: prompter))
        let request = WorkRequest(goal: "Add a hello world message to NewFile.md", mayChange: true)
        var policy = SessionPolicy(workspaceRoots: [workspace.root])
        policy.interactive = true
        _ = await dispatcher.run(SessionRequest(text: request.goal, rootKind: WorkflowKind.worker, input: try JSONValue.encode(request), interface: .test, workingDirectory: workspace.root), policy: policy)
        #expect(try workspace.read("NewFile.md") == "# New File\nHello, world!\n")
        #expect(prompter.requests.map(\.toolName) == ["text.append"])
        #expect(prompter.requests.first?.preview == "Hello, world!", "the user approves the exact text added")
    }

    @Test func directAnswersSeeWhatWorkFound() {
        let request = Prompts.respond("what is the name of that file?", history: [ChatTurn(role: .assistant, text: "Created it.", checked: true)],
                                      memory: ["Asked worker: create a markdown file\nChanged on the Mac:\n- Created ./NewFile.md"])
        #expect(request.prompt.contains("- Created ./NewFile.md"))
        #expect(request.prompt.contains("prefer these over the conversation"))
    }
}

@Suite struct ReplayRegressionTests {
    /// The working folder's own path components do not name its parent: the thinker's task text contains the full
    /// working-folder path, and a random-looking temporary folder name made the parent look named.
    @Test func theParentFolderIsNotNamedByTheWorkspacePath() throws {
        let workspace = try Workspace()
        let parent = (workspace.root as NSString).deletingLastPathComponent
        let vet = CallVetting(workingDirectory: workspace.root, allowed: Set(AgentTool.allCases), roots: [workspace.root],
                              request: "Tell me the size of the directory\nFind the size of the directory at \(workspace.root).")
        #expect(!vet.isNamed(parent))
        #expect((try? vet.vet(ToolCall(tool: .fileInfo, path: parent)).get()) == nil)
        #expect((try? vet.vet(ToolCall(tool: .fileInfo, path: workspace.root)).get()) != nil)
    }

    @Test func fileContentKnowsTheKindOfFile() {
        let prompt = Prompts.fileContent(WorkRequest(goal: "Create notes.md"), path: "/p/notes.md", known: []).prompt
        #expect(prompt.contains("The file is a Markdown document"))
    }
}

@Suite struct GitCommandTests {
    /// `git status` names each change in words; condensing it once turned deleted files into "created" ones. Other
    /// Git output (a long log) is condensed like any command's.
    @Test func statusIsNeverCondensed() {
        let text = String(repeating: "x", count: 3_000)
        for command in [["git", "status"], ["git", "-C", ".", "status", "--branch"], ["git status | head -50"]] {
            #expect(!Observation(origin: .call(ToolCall(tool: .runCommand, command: command)), text: text).needsCondensing, "\(command)")
        }
        #expect(Observation(origin: .call(ToolCall(tool: .runCommand, command: ["git", "log"])), text: text).needsCondensing)
        #expect(ToolCall(tool: .runCommand, command: ["/usr/bin/git", "show", "HEAD"]).gitSubcommand == "show")
        #expect(ToolCall(tool: .runCommand, command: ["ls", "status"]).gitSubcommand == nil)
    }

    /// Git reads a bare date at the current time of day, which lists the wrong day's commits; a day starts at
    /// midnight. Dates with a time and other programs are left alone.
    @Test func bareDatesInGitFiltersStartAtMidnight() {
        #expect(CallVetting.gitDaysFromMidnight(["git", "log", "--since=2026-09-28", "--until=2026-09-29"])
            == ["git", "log", "--since=2026-09-28 00:00", "--until=2026-09-29 00:00"])
        #expect(CallVetting.gitDaysFromMidnight(["git", "log", "--after", "2026-09-28"]) == ["git", "log", "--after", "2026-09-28 00:00"])
        #expect(CallVetting.gitDaysFromMidnight(["git", "log", "--since=2026-09-28 10:00"]) == ["git", "log", "--since=2026-09-28 10:00"])
        #expect(CallVetting.gitDaysFromMidnight(["git log --since=2026-09-28 --until=2026-09-29 | head"])
            == ["git log --since=\"2026-09-28 00:00\" --until=\"2026-09-29 00:00\" | head"])
    }

    /// External diff programs and conversion filters stay off per command: the environment's empty
    /// `diff.external` made a plain `git diff` fail.
    @Test func diffsAreGitsOwn() {
        #expect(ToolRunner.builtInDiffs(["git", "diff", "--cached"]) == ["git", "diff", "--no-ext-diff", "--no-textconv", "--cached"])
        #expect(ToolRunner.builtInDiffs(["/usr/bin/git", "-C", ".", "show", "HEAD"]) == ["/usr/bin/git", "-C", ".", "show", "--no-ext-diff", "--no-textconv", "HEAD"])
        #expect(ToolRunner.builtInDiffs(["git diff --stat | head"]) == ["git diff --no-ext-diff --no-textconv --stat | head"])
        #expect(ToolRunner.builtInDiffs(["cd Sources && git log -p"]) == ["cd Sources && git log --no-ext-diff --no-textconv -p"])
        #expect(ToolRunner.builtInDiffs(["git", "status"]) == ["git", "status"])
        #expect(ToolRunner.builtInDiffs(["ls", "diff"]) == ["ls", "diff"])
    }

    @Test func vettingFixesTheDatesAndKnowsWhatIsReadOnly() throws {
        let workspace = try Workspace()
        let vet = CallVetting(workingDirectory: workspace.root, allowed: Set(AgentTool.allCases), roots: [workspace.root])
        let log = try vet.vet(ToolCall(tool: .runCommand, command: ["git", "log", "--since=2026-09-28"])).get()
        #expect(log.command == ["git", "log", "--since=2026-09-28 00:00"])
        #expect(vet.isReadOnlyCommand(log))
        #expect(!vet.isReadOnlyCommand(ToolCall(tool: .runCommand, command: ["git", "commit", "-m", "x"])))
        #expect(!vet.isReadOnlyCommand(ToolCall(tool: .listDirectory)), "only commands are commands")
    }
}
