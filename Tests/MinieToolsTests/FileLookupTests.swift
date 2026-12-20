import Foundation
import Testing
@testable import MinieActors
@testable import MinieCore

@Suite struct FileLookupTests {
    @Test func preservesTheLiteralAndItsRole() {
        let cases: [(String, FileLookup.Match, String, String)] = [
            ("Find the file named draft.md. Give its relative path.", .exact, "draft.md", "."),
            ("Find \"Q4 bills.csv\" by name and return its relative path.", .exact, "Q4 bills.csv", "."),
            ("I want the relative path of the file whose name is exactly X.pdf.", .exact, "X.pdf", "."),
            ("List the relative paths of all *.csv files under this folder.", .glob, "*.csv", "."),
            ("Show relative paths of files with July in the filename.", .substring, "July", "."),
            ("Under Docs only, which paths match *.txt?", .glob, "*.txt", "Docs"),
            ("Which file mentions \"minutes.md\" in its text? Give the relative path.", .contents, "minutes.md", "."),
            ("Where does TICKET-91 appear? Give the relative file path.", .contents, "TICKET-91", "."),
            ("Look inside the documents for \"Owner: Lee\". Return the matching paths.", .contents, "Owner: Lee", "."),
            ("Find files containing 'two  spaces' in records/old.", .contents, "two  spaces", "records/old"),
        ]
        for (text, match, query, folder) in cases {
            #expect(FileLookup.parse(text) == FileLookup(match: match, query: query, folder: folder), "\(text)")
        }
    }

    @Test func leavesAmbiguousOrCompoundRequestsToTheAgent() {
        for text in [
            "Find it by name", "Where does it appear? Give file paths.", "Which files mention that?",
            "Under docs, find files named test.txt in archive", "Which files mention \"a\" or \"b\"?",
            "Find files containing X and summarize them", "Rename the file named test.txt to other.txt",
            "Find files with invoice in the name modified last week", "Search files for https://example.com",
            "Find files containing \"R&D\" under ../private", "Find files named x in /tmp", "Find files named foo in there",
            "Find the file whose name is exactly \"log?.txt\"", "Find files with \"*\" in their names",
        ] {
            #expect(FileLookup.parse(text) == nil, "\(text)")
        }
    }

    private func ask(_ text: String, in workspace: Workspace, action: String = "tools", grantRead: Bool = true) async -> SessionResult {
        let model = StepModel([], decide: ["action": .string(action), "changes_mac": false, "goal": "Look up the file"])
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Actors.handlers(), model: model.model))
        let request = SessionRequest(text: text, rootKind: ActorKind.chat, interface: .test, workingDirectory: workspace.root)
        let policy = SessionPolicy(readOnly: true, workspaceRoots: grantRead ? [workspace.root] : [], interactive: false)
        let result = await dispatcher.run(request, policy: policy)
        #expect(model.model.requests.map(\.templateID) == ["think.file"])
        return result
    }

    @Test func contentHitsUseTheRequestedScopeAndDeduplicatePaths() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        try FileManager.default.createDirectory(atPath: workspace.root + "/inbox", withIntermediateDirectories: false)
        let source = try workspace.write("inbox/A.txt", "Blue Harbor\nBlue Harbor\n")
        try workspace.write("inbox/Blue Harbor.txt", "a distraction")
        try workspace.write("outside.txt", "Blue Harbor\n")
        let result = await ask("Only in inbox, find files containing \"Blue Harbor\" and give workspace-relative paths.", in: workspace)
        let reply = try #require(result.output?.decoded(Reply.self))
        #expect(result.status == .completed)
        #expect(reply.reply == "inbox/A.txt")
        #expect(result.sources.map(\.identity) == [source])
        #expect(reply.memory?.contains("inbox/A.txt") == true)
        #expect(reply.report?.findings.map(\.source) == ["inbox/A.txt"])
        #expect(reply.contextUse != nil)
    }

    @Test func exactNamesExcludeBackupsAndPartialSearchesExposeLimits() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        let file = try workspace.write("note.md", "")
        try workspace.write("note.md.bak", "")
        let result = await ask("Find the file named note.md.", in: workspace, action: "worker")
        #expect(result.output?.decoded(Reply.self)?.reply == "note.md")
        #expect(result.sources.map(\.identity) == [file])
        let both = await ask("List files with note in their names", in: workspace)
        #expect(both.output?.decoded(Reply.self)?.reply == "note.md\nnote.md.bak")
        #expect(both.sources.count == 2)
        for i in 1...25 { try workspace.write("extra-\(i).md", "") }
        let truncated = await ask("List all *.md files", in: workspace)
        #expect(truncated.status == .partial)
        #expect(truncated.output?.decoded(Reply.self)?.reply.contains("incomplete") == true)
        #expect(truncated.warnings.contains { $0.code == "truncated" })
    }

    @Test func skippedFilesAndFailedScopesAreDistinguishedFromNoHits() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        try workspace.write("binary", "\0needle")
        let result = await ask("Which files contain the phrase \"needle\"? Give relative paths.", in: workspace)
        #expect(result.output?.decoded(Reply.self)?.reply.contains("Skipped 1") == true)
        #expect(result.sources.isEmpty)
        let missing = await ask("Find files containing needle under absent", in: workspace)
        #expect(missing.status == .partial)
        #expect(missing.output?.decoded(Reply.self)?.report?.status == .failed)
    }

    @Test func refusesScopeThatResolvesOutsideTheWorkspace() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        let outside = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: outside.root) }
        try outside.write("secret.txt", "needle")
        try FileManager.default.createSymbolicLink(atPath: workspace.root + "/alias", withDestinationPath: outside.root)
        let denied = await ask("Find files containing needle under alias", in: workspace)
        #expect(denied.status == .partial)
        #expect(denied.warnings.contains { $0.code == FailureCode.permissionDenied.rawValue })
        #expect(denied.sources.isEmpty)
    }

    @Test func requiresReadPermissionEvenForAnExplicitLookup() async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        try workspace.write("private.txt", "needle")
        let denied = await ask("Find files containing needle", in: workspace, grantRead: false)
        #expect(denied.status == .partial)
        #expect(denied.warnings.contains { $0.code == FailureCode.permissionRequired.rawValue })
        #expect(denied.sources.isEmpty)
        #expect(denied.output?.decoded(Reply.self)?.reply.contains("private.txt") == false)
    }
}
