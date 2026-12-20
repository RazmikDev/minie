import Foundation
import MinieTesting
import Testing
@testable import MinieActors
@testable import MinieCore

@Suite struct FileChangeTests {
    private let worker = WorkerChangeTests()

    @Test func folderCopiesKeepTheNameAndRequireAnExistingDestination() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        try workspace.write("data set.md", "data")
        try FileManager.default.createDirectory(atPath: workspace.root + "/outputs", withIntermediateDirectories: false)
        let prompter = ScriptedPrompter([.allow(.once)])
        let model = StepModel([], mayChange: true)
        let result = await worker.ask(#"Would you please copy "data set.md" into the outputs directory?"#,
                                      in: workspace, model: model, prompter: prompter)
        #expect(result.status == .completed)
        #expect(try workspace.read("outputs/data set.md") == "data")
        #expect(try workspace.read("data set.md") == "data")
        #expect(model.model.requests.map(\.templateID) == ["think.file"])
        let missing = await worker.ask(#"I want another copy of "data set.md" in missing."#,
                                       in: workspace, model: StepModel([], mayChange: true), prompter: prompter)
        #expect(missing.status == .partial)
        #expect(prompter.requests.count == 1)
        #expect(!worker.exists(workspace, "missing"))
    }

    @Test func nestedRenameKeepsParentAndReturnsTheVerifiedResult() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        try FileManager.default.createDirectory(atPath: workspace.root + "/folder", withIntermediateDirectories: false)
        try workspace.write("folder/old name.txt", "original")
        try workspace.write("old name.txt", "unrelated")
        let prompter = ScriptedPrompter([.allow(.once)])
        let model = StepModel([], mayChange: true)
        let result = await worker.ask(#"Rename "folder/old name.txt" to "new name.txt"."#, in: workspace, model: model, prompter: prompter)
        let reply = try #require(result.output?.decoded(Reply.self))
        #expect(result.status == .completed)
        #expect(try workspace.read("folder/new name.txt") == "original")
        #expect(try workspace.read("old name.txt") == "unrelated")
        #expect(!worker.exists(workspace, "folder/old name.txt"))
        #expect(prompter.requests.map(\.toolName) == ["files.transfer"])
        #expect(reply.reply == reply.report?.changes.first)
        #expect(reply.reply.contains("folder/new name.txt"))
        #expect(model.model.requests.map(\.templateID) == ["think.file"])
    }

    @Test func noGuessingMissingSourcesFoldersOrTargets() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        try workspace.write("list.md", "notes")
        try FileManager.default.createSymbolicLink(atPath: workspace.root + "/link.md", withDestinationPath: "list.md")
        for folder in ["a", "b"] {
            try FileManager.default.createDirectory(atPath: workspace.root + "/" + folder, withIntermediateDirectories: false)
            try workspace.write(folder + "/report.md", folder)
        }
        for (text, reason) in [
            ("Copy list.md into absent", "not found"),
            ("Move absent/list.md into a", "does not exist"),
            ("Rename link.md to new.md", "symbolic link"),
            ("Rename report.md to other.md", "a/report.md"),
            ("Copy b/report.md into a", "already exists"),
        ] {
            let prompter = ScriptedPrompter()
            let result = await worker.ask(text, in: workspace, model: StepModel([], mayChange: true), prompter: prompter)
            #expect(result.status == .partial)
            #expect(result.output?.decoded(Reply.self)?.reply.contains(reason) == true, "\(text)")
            #expect(prompter.requests.isEmpty)
        }
        #expect(try workspace.read("list.md") == "notes")
    }

    @Test func literalEditsRequireAUniqueMatchAndRespectTheLabel() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        try workspace.write("my notes.md", "Day: Fri\nName: Day\n")
        let prompter = ScriptedPrompter([.allow(.once)])
        for text in [#"In "my notes.md", replace Day with Date"#, #"In "my notes.md", change the name from Fri to Mon"#] {
            let result = await worker.ask(text, in: workspace, model: StepModel([], mayChange: true), prompter: prompter)
            #expect(result.status == .partial)
            #expect(prompter.requests.isEmpty)
        }
        let result = await worker.ask(#"In "my notes.md", change the day from Fri to Mon."#, in: workspace,
                                      model: StepModel([], mayChange: true), prompter: prompter)
        #expect(result.status == .completed)
        #expect(prompter.requests.map(\.toolName) == ["text.replace"])
        #expect(try workspace.read("my notes.md") == "Day: Mon\nName: Day\n")
    }

    @Test func instructionsOrNegationsCannotBecomeActionsThroughALossyGoal() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        try workspace.write("x.md", "keep")
        for text in ["How should I move x.md to y.md?", "Do not move x.md to y.md."] {
            let prompter = ScriptedPrompter([.allow(.once)])
            let model = StepModel([StepModel.round(WorkerChangeTests.call("move", "x.md", destination: "y.md"))],
                                  brief: "Move x.md to y.md")
            _ = await worker.ask(text, in: workspace, model: model, prompter: prompter)
            #expect(prompter.requests.isEmpty)
            #expect(try workspace.read("x.md") == "keep")
        }
    }

    @Test func denialStopsTheBatchAndLaterRounds() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        let prompter = ScriptedPrompter([.deny, .allow(.once)])
        let model = StepModel([
            StepModel.round(WorkerChangeTests.call("create_folder", "a"), WorkerChangeTests.call("create_folder", "b")),
            StepModel.round(WorkerChangeTests.call("create_folder", "c")),
        ])
        let result = await worker.ask("Create folders a and b", in: workspace, model: model, prompter: prompter)
        #expect(result.status == .partial)
        #expect(prompter.requests.count == 1)
        #expect(model.model.requests.filter { $0.templateID == "worker.step" }.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: workspace.root).isEmpty)
    }

    @Test func noEffectDoesNotCompleteAChange() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        let result = await worker.ask("Make a folder for today's logs", in: workspace, model: StepModel([], mayChange: true), prompter: nil)
        #expect(result.status == .partial)
        #expect(result.output?.decoded(Reply.self)?.report?.problems.contains("No change was applied.") == true)
    }

    @Test func unavailableWebRequestsStopBeforeLocalSearchOrGeneration() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        for (text, offline) in [("Search the web for concert tickets", false), ("Fetch https://example.com", true)] {
            let result = await worker.ask(text, in: workspace, model: StepModel([]), prompter: nil, offline: offline)
            #expect(result.status == .partial)
            #expect(result.usage.generations == 0 && result.usage.toolCalls == 0)
            #expect(result.warnings.contains { $0.code == "webUnavailable" })
        }
    }

    @Test func ambiguousOrCompoundRequestsStayWithTheGeneralWorker() {
        for text in ["Copy it to docs", "Rename x.md to y.md and move it", "Move \"x.md to docs", "If possible, move x.md to docs",
                     "How can I copy x.md to docs?", "In x.md replace one with two and send the file",
                     "Could you copy x.md there?", "Rename x.md to that", "Could you copy x.md to it?",
                     "Could you tell me how to move x.md to the docs folder?"] {
            #expect(FileChange.parse(text) == nil)
        }
    }

    @Test func continuationOffsetsMustUseTheWholeQuery() {
        #expect(ObservationText.startLine(in: "CASE-298") == nil)
        #expect(ObservationText.startLine(in: "look up 42") == nil)
        for query in ["from line 42", "42", "startLine=42", "Line 42"] {
            #expect(ObservationText.startLine(in: query) == 42)
        }
    }
}
