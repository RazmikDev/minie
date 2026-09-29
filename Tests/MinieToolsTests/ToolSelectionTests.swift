import Foundation
import MinieTesting
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieWorkflows

@Suite struct ToolGroupTests {
    @Test func onlyPlausibleGroupsAreMatched() {
        #expect(ToolGroup.candidates(for: "what files are in Sources?", mayChange: false, readOnly: true) == [.files])
        #expect(ToolGroup.candidates(for: "show the last commits on this branch", mayChange: false, readOnly: true) == [.git])
        #expect(ToolGroup.candidates(for: "what date is it in 10 days?", mayChange: false, readOnly: true) == [.system])
        #expect(ToolGroup.candidates(for: "which swift version is installed?", mayChange: false, readOnly: false) == [.commands])
        #expect(!ToolGroup.candidates(for: "which swift version is installed?", mayChange: false, readOnly: true).contains(.commands), "quick lookups never run commands")
        #expect(ToolGroup.candidates(for: "create notes.md", mayChange: true, readOnly: false) == [.files, .changes])
        #expect(!ToolGroup.candidates(for: "create notes.md", mayChange: false, readOnly: false).contains(.changes), "no change tools without change intent")
    }

    @Test func workersAreOfferedTheMatchedGroupsAndTheFileTools() {
        let offered = AgentTool.offered(for: WorkRequest(goal: "g", tools: ToolGroup.git.tools))
        #expect(offered == ToolGroup.files.tools + ToolGroup.git.tools)
        #expect(AgentTool.offered(for: WorkRequest(goal: "g", tools: ToolGroup.changes.tools)).allSatisfy { !$0.changesFiles }, "change intent still gates file changes")
        #expect(AgentTool.offered(for: WorkRequest(goal: "g")).count == AgentTool.offered(mayChange: false).count, "nothing matched: every allowed tool")
    }
}

@Suite struct CallVettingTests {
    func vetting(_ workspace: Workspace, mayChange: Bool = true, readOnly: Bool = false) -> CallVetting {
        CallVetting(workingDirectory: workspace.root, allowed: CallVetting.allowed(mayChange: mayChange, readOnly: readOnly))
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
        #expect(reason(vetting(workspace, readOnly: true).vet(ToolCall(tool: .runCommand, command: ["ls"])))?.contains("not available") == true)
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
        ["thought": "", "action": .string(action), "goal": .string(goal), "changes_mac": .bool(changes), "calls": .array(calls)]
    }

    /// The selector returns names only; each plausible group gets its own pick, which sees only its own tools.
    @Test func theSelectorReturnsToolNamesFromOnePickPerGroup() async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: Self.decide("tools", goal: "", calls: [StepModel.call("read_file", "README.md"), StepModel.call("git_log", ".")]))
        let result = await run(WorkflowKind.selectTools, "q", input: ToolSelectRequest(query: "show README.md and the latest commits", readOnly: true), in: workspace, model: model)
        #expect(result.output?.decoded(ToolSelection.self)?.tools == [.readFile, .gitLog])
        let picks = model.model.requests.filter { $0.templateID == "tools.pick" }
        #expect(Set(picks.compactMap(ScriptedMatch.group(of:))) == [.files, .git])
        let files = try #require(picks.first { ScriptedMatch.group(of: $0) == .files })
        #expect(files.prompt.contains("- read_file:") && !files.prompt.contains("git_log"), "a group sees only its own tools")
    }

    /// More than two selected tools: the thinker reviews each in turn, seeing what it already approved, and writes
    /// calls only for the approved ones.
    @Test func manySelectedToolsAreReviewedOneByOne() async throws {
        let workspace = try Workspace()
        try workspace.write("README.md", "hi\n")
        let model = StepModel([], decide: Self.decide("tools", goal: "What is in README.md?", calls: [
            StepModel.call("list_directory", "."), StepModel.call("read_file", "README.md"),
            StepModel.call("search_file_names", ".", "README"), StepModel.call("file_info", "README.md"),
        ]), approve: { $0 != "search_file_names" })
        let (decision, requests) = try await think("what is in README.md?", in: workspace, model: model)
        let reviews = requests.filter { $0.templateID == "think.review" }
        #expect(reviews.count == 4)
        #expect(reviews[0].prompt.contains("Approved so far: none"))
        #expect(reviews[3].prompt.contains("Approved so far: list_directory, read_file"))
        let lookup = try #require(requests.first { $0.templateID == "think.calls" })
        #expect(!lookup.prompt.contains("search_file_names"), "calls are written only for approved tools")
        #expect(decision.kind == .tools)
        #expect(decision.calls.map(\.tool) == [.listDirectory, .readFile, .fileInfo])
    }

    /// The user's own words name Git, so git_status survives the review whatever the model says of it.
    @Test func toolsTheRequestNamesAreNotReviewedAway() async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: Self.decide("tools", goal: "Summarize the changes", calls: [
            StepModel.call("list_directory", "."), StepModel.call("file_info", "."), StepModel.call("read_file", "x"), StepModel.call("git_status", "."),
        ]), approve: { _ in false })
        let (_, requests) = try await think("sum up the changes in the repo", in: workspace, model: model)
        let reviewed = requests.filter { $0.templateID == "think.review" }.map(\.prompt)
        #expect(!reviewed.contains { $0.contains("Selected tool: git_status") }, "git_status is kept without review")
        let lookup = try #require(requests.first { $0.templateID == "think.calls" })
        #expect(lookup.prompt.contains("git_status(path)"))
    }

    /// The thinker's calls cross the vetting gate: a vague search never reaches the chat.
    @Test func vettedOutCallsNeverReachTheChat() async throws {
        let workspace = try Workspace()
        try workspace.write("a.swift", "x\n")
        let model = StepModel([], decide: Self.decide("tools", goal: "What file types are here?", calls: [
            StepModel.call("search_file_names", ".", "file"), StepModel.call("list_directory", "."),
        ]))
        let (decision, requests) = try await think("What file type do you see?", in: workspace, model: model)
        #expect(requests.filter { $0.templateID == "think.review" }.isEmpty, "two tools need no review")
        #expect(decision.calls.map(\.tool) == [.listDirectory])
    }

    /// Git status describes the whole repository: calls that differ only by the folder inside it are one call.
    @Test func repositoryWideCallsAreNotRepeatedPerFolder() async throws {
        let workspace = try Workspace()
        try FileManager.default.createDirectory(atPath: workspace.root + "/Documentation", withIntermediateDirectories: true)
        let model = StepModel([], decide: Self.decide("tools", goal: "Inspect the Git status", calls: [
            StepModel.call("git_status", "."), StepModel.call("git_status", "Documentation"),
        ]))
        let (decision, _) = try await think("inspect git status", in: workspace, model: model)
        #expect(decision.calls == [ToolCall(tool: .gitStatus, path: ".")])
    }

    @Test func instantSkipsSelection() async throws {
        let workspace = try Workspace()
        let model = StepModel([], decide: Self.decide("tools", goal: "list", calls: [StepModel.call("list_directory", ".")]))
        let (_, requests) = try await think("list the files here", in: workspace, model: model, budget: .capped)
        #expect(!requests.contains { $0.templateID == "tools.pick" })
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
        let model = StepModel([], decide: ["calls": [StepModel.call("git_log", ".")]])
        _ = await work(WorkRequest(goal: "Show the latest commits"), in: workspace, model: model)
        #expect(model.model.requests.contains { $0.templateID == "tools.pick" })
        let step = try #require(model.model.requests.first { $0.templateID == "agent.step" })
        #expect(step.prompt.contains("git_log(path)") && step.prompt.contains("read_file(path, query)"))
        #expect(!step.prompt.contains("current_time()"), "tools the task does not need are not offered")
    }

    /// A task with independent parts is split: sub-workers run in parallel, inherit the parent's tools (no second
    /// selection), and their reports are merged.
    @Test func aMultiPartTaskIsSplitIntoSubWorkers() async throws {
        let workspace = try Workspace()
        try workspace.write("A.md", "alpha\n")
        try workspace.write("B.md", "beta\n")
        let model = StepModel([], decide: ["calls": [StepModel.call("read_file", "A.md")]], split: ["Read A.md", "Read B.md"])
        let result = await work(WorkRequest(goal: "Compare A.md and B.md"), in: workspace, model: model)
        let templates = model.model.requests.map(\.templateID)
        #expect(templates.filter { $0 == "worker.split" }.count == 1, "only the parent plans: \(templates)")
        #expect(templates.filter { $0 == "tools.pick" }.count == 1, "sub-workers inherit the selection")
        let steps = model.model.requests.filter { $0.templateID == "agent.step" }
        #expect(steps.contains { $0.prompt.contains("G Read A.md") } && steps.contains { $0.prompt.contains("G Read B.md") })
        let report = try #require(result.output?.decoded(WorkReport.self))
        #expect(report.status != .failed)
        #expect(result.taskCount >= 4, "worker, selector and two sub-workers")
    }

    @Test func oneTaskIsNotSplit() async throws {
        let workspace = try Workspace()
        let model = StepModel([], split: ["x", "y"])
        _ = await work(WorkRequest(goal: "What is the package name?"), in: workspace, model: model)
        #expect(!model.model.requests.contains { $0.templateID == "worker.split" }, "no part markers, no planning generation")
    }

    /// Orientation searches skip tool names and other groups' words: a Git question does not search the files for
    /// "Git" and "git_status".
    @Test func orientationDoesNotSearchForToolVocabulary() async throws {
        let workspace = try Workspace()
        try workspace.write("notes.md", "Git is mentioned here, and git_status too.\n")
        let model = StepModel([])
        _ = await work(WorkRequest(goal: "Inspect Git status using git_status"), in: workspace, model: model)
        let step = try #require(model.model.requests.first { $0.templateID == "agent.step" })
        #expect(!step.prompt.contains("search_file_contents(., \"Git\")") && !step.prompt.contains("\"git_status\""))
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

    @Test func splittingIsOfferedOnlyForMultiPartTasks() {
        #expect(!WorkerAgent.looksMultiPart("Create a new file at /tmp/x/new_file.md with markdown content."))
        #expect(WorkerAgent.looksMultiPart("Compare A.md and B.md"))
    }

    @Test func fileContentKnowsTheKindOfFile() {
        let prompt = Prompts.fileContent(WorkRequest(goal: "Create notes.md"), path: "/p/notes.md", known: []).prompt
        #expect(prompt.contains("The file is a Markdown document"))
    }
}

@Suite struct GitStatusRenderingTests {
    @Test func statusIsInWordsAndGroupedByChange() {
        let status = GitStatus(branch: "main", upstream: nil, ahead: 0, behind: 0, entries: [
            .init(path: "Root.swift", staged: "D", unstaged: "."),
            .init(path: "Respond.swift", staged: "D", unstaged: "."),
            .init(path: "WorkerAgent.swift", staged: "R", unstaged: "."),
            .init(path: "Chat.swift", staged: ".", unstaged: "M"),
        ], untracked: ["LocalAgent.swift"], conflicted: [])
        let text = ObservationText.gitStatus(status, repository: "/r/minie")
        #expect(text.contains("Staged, deleted (2): Root.swift, Respond.swift"))
        #expect(text.contains("Staged, renamed (1): WorkerAgent.swift"))
        #expect(text.contains("Not staged, modified (1): Chat.swift"))
        #expect(text.contains("Untracked, new and not added (1): LocalAgent.swift"))
    }

    @Test func statusIsNeverCondensed() {
        let observation = Observation(origin: .call(ToolCall(tool: .gitStatus)), text: String(repeating: "x", count: 3_000))
        #expect(!observation.needsCondensing)
    }
}
