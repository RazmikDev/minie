import Foundation
import MinieTesting
import Testing
@testable import MinieActors
@testable import MinieCore

@Suite struct MutationPathTests {
    private func gate(_ workspace: Workspace, message: String = "") -> CallVetting {
        CallVetting(workingDirectory: workspace.root, allowed: Set(ActorTool.allCases), roots: [workspace.root],
                    request: message + "\nThe worker proposes ../archive", originalMessage: message)
    }

    @Test func omittedMutationPathNeverDefaultsToTheCurrentFolder() throws {
        for tool in ActorTool.allCases where tool.changesFiles {
            let json: JSONValue = ["tool": .string(tool.rawValue), "destination": "archive", "query": "before", "content": "after"]
            let call = try json.decode(ToolCall.self)
            #expect(call.validated() == nil)
        }
        #expect(ToolCall(tool: .listDirectory, path: "").validated()?.path == ".")
    }

    @Test func workspaceRootsCannotBeTransferredEvenThroughAliases() throws {
        let workspace = try Workspace()
        try FileManager.default.createSymbolicLink(atPath: workspace.root + "/alias", withDestinationPath: workspace.root)
        let other = try Workspace()
        var vet = gate(workspace, message: "Move \(other.root) into archive")
        vet.roots.append(other.root)
        for tool in [ActorTool.moveItem, .copyItem] {
            for path in [".", "./", workspace.root, "alias", other.root] {
                let call = ToolCall(tool: tool, path: path, destination: "archive")
                #expect(throws: CallVetting.Rejection.self) { try vet.vet(call).get() }
            }
        }
    }

    @Test func mutationsNeverRepairMissingPaths() throws {
        let workspace = try Workspace()
        try workspace.write("draft.txt", "original")
        let vet = gate(workspace)
        for tool in [ActorTool.moveItem, .copyItem, .replaceText, .appendText] {
            let call = ToolCall(tool: tool, path: "missing/draft.txt", query: "original", destination: "archive", content: "updated")
            #expect(throws: CallVetting.Rejection.self) { try vet.vet(call).get() }
        }
        #expect(try vet.vet(ToolCall(tool: .readFile, path: "missing/draft.txt")).get().path == "./draft.txt")
    }

    @Test func fileMovedAfterVettingNeverRetargetsAnotherFile() async throws {
        let workspace = try Workspace()
        try workspace.write("draft.txt", "unrelated")
        try FileManager.default.createDirectory(atPath: workspace.root + "/inbox", withIntermediateDirectories: false)
        let source = try workspace.write("inbox/draft.txt", "target")
        let call = try gate(workspace).vet(ToolCall(tool: .moveItem, path: "inbox/draft.txt", destination: "final.txt")).get()
        try FileManager.default.moveItem(atPath: source, toPath: workspace.root + "/other.txt")
        let handler = ClosureHandler("move", retrySafety: .requiresReconciliation) { context in
            _ = try await ToolRunner(context).attempt(call, limit: 500).get()
            return .completed(nil)
        }
        let prompter = ScriptedPrompter()
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [handler], prompter: prompter))
        let request = SessionRequest(text: "Move inbox/draft.txt", rootKind: handler.kind, interface: .test, workingDirectory: workspace.root)
        let result = await dispatcher.run(request, policy: workspace.policy)
        #expect(result.failures.first?.code == .invalidInput)
        #expect(prompter.requests.isEmpty)
        #expect(try workspace.read("draft.txt") == "unrelated")
    }

    @Test func outsidePathsMustComeFromTheOriginalMessage() throws {
        let workspace = try Workspace()
        try workspace.write("draft.txt", "original")
        let transfer = ToolCall(tool: .copyItem, path: "draft.txt", destination: "../archive")
        for target in ["archive", "../../archive", "../archive/b", "../archive-more"] {
            let vet = gate(workspace, message: "Copy draft.txt to \(target)")
            #expect(throws: CallVetting.Rejection.self) { try vet.vet(transfer).get() }
        }
        let explicit = gate(workspace, message: "Copy draft.txt to \"../archive\".")
        #expect(try explicit.vet(transfer).get().destination == CanonicalPath.resolved("../archive", relativeTo: workspace.root))

        let outside = try Workspace()
        let file = try outside.write("draft.txt", "other")
        let move = ToolCall(tool: .moveItem, path: file, destination: "final.txt")
        #expect(throws: CallVetting.Rejection.self) { try gate(workspace, message: "Rename draft.txt").vet(move).get() }
        #expect(try gate(workspace, message: "Rename \(file) to final.txt.").vet(move).get().path == file)
        let home = ToolCall(tool: .copyItem, path: "draft.txt", destination: CanonicalPath.resolved("~/Downloads"))
        #expect(try gate(workspace, message: "Copy draft.txt to ~/Downloads.").vet(home).get().destination == home.destination)
    }
}
