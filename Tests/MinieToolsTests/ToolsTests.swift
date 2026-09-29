import Foundation
import MinieTesting
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieWorkflows

/// A temporary directory used as the session workspace.
struct Workspace {
    let root: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "minie-ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        root = CanonicalPath.resolved(url.path)
    }

    @discardableResult
    func write(_ name: String, _ text: String) throws -> String {
        let path = (root as NSString).appendingPathComponent(name)
        try Data(text.utf8).write(to: URL(filePath: path))
        return path
    }

    func read(_ name: String) throws -> String {
        try String(contentsOfFile: (root as NSString).appendingPathComponent(name), encoding: .utf8)
    }

    /// A shell script the tests run as a program that is not one macOS ships, so the classifier cannot vouch for it.
    @discardableResult
    func script(_ name: String, _ body: String) throws -> String {
        let path = try write(name, "#!/bin/sh\n\(body)\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    var policy: SessionPolicy { SessionPolicy(workspaceRoots: [root]) }
}

func run(
    _ kind: TaskKind,
    input: JSONValue,
    policy: SessionPolicy,
    model: FakeModel? = nil,
    prompter: (any PermissionPrompter)? = nil,
    text: String = "request"
) async -> SessionResult {
    let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model, prompter: prompter))
    return await dispatcher.run(SessionRequest(text: text, rootKind: kind, input: input, interface: .test), policy: policy)
}

/// Runs one tool call as a session's only task, so the dispatcher's permission and effect handling applies.
func runTool<Tool: MinieTool>(
    _ tool: Tool,
    _ arguments: Tool.Arguments,
    policy: SessionPolicy,
    prompter: (any PermissionPrompter)? = nil,
    sink: any EventSink = NullEventSink()
) async -> SessionResult {
    let handler = ClosureHandler("tool", retrySafety: .requiresReconciliation) { context in
        let outcome = try await context.invoke(tool, arguments)
        return TaskResult(status: .completed, value: .structured(try JSONValue.encode(outcome.value)), warnings: outcome.warnings, sources: outcome.sources, effects: outcome.effects)
    }
    let dispatcher = Dispatcher(environment: RuntimeEnvironment(handlers: [handler], prompter: prompter))
    return await dispatcher.run(SessionRequest(text: "tool", rootKind: "tool", interface: .test), policy: policy, sink: sink)
}

final class EditingPrompter: PermissionPrompter, Sendable {
    let edit: @Sendable () -> Void
    init(edit: @escaping @Sendable () -> Void) { self.edit = edit }
    func decide(_ request: PermissionRequest) async -> PermissionDecision {
        edit()
        return .allow(.once)
    }
}

@Suite struct ReadFileToolTests {
    let context = ToolExecutionContext(sessionID: SessionID(), taskID: TaskID(), invocationID: ToolInvocationID(), policy: SessionPolicy(), timeout: .seconds(5), emitOutput: { _, _ in })

    @Test func boundedReadReportsTruncationAndContinuation() async throws {
        let workspace = try Workspace()
        let path = try workspace.write("big.txt", (1 ... 100).map { "line \($0)" }.joined(separator: "\n") + "\n")
        let outcome = try await ReadFileTool().execute(.init(path: path, maxBytes: 64), context: context)
        // "line N" is 7 bytes + newline for N < 10, so 64 bytes hold lines 1-9.
        #expect(outcome.value.lines == 1 ... 9)
        #expect(outcome.value.totalLines == 100)
        #expect(outcome.value.truncated)
        #expect(outcome.truncation?.continuation == "startLine=10")
        #expect(outcome.sources.first?.locator == "L1-L9")
        #expect(outcome.sources.first?.revision == outcome.value.digest)

        let next = try await ReadFileTool().execute(.init(path: path, startLine: 10, maxBytes: 64), context: context)
        #expect(next.value.text.hasPrefix("line 10"))
    }

    @Test func rejectsBinaryContent() async throws {
        let workspace = try Workspace()
        let path = (workspace.root as NSString).appendingPathComponent("bin")
        try Data([0x7F, 0x45, 0x00, 0x01]).write(to: URL(filePath: path))
        await #expect(throws: TaskFailure.self) { try await ReadFileTool().execute(.init(path: path), context: context) }
    }

    @Test func symlinkEscapeIsCheckedOnTheResolvedPath() throws {
        let workspace = try Workspace()
        let outside = try Workspace()
        let secret = try outside.write("secret.txt", "s")
        let link = (workspace.root as NSString).appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: secret)
        let effects = try ReadFileTool().effects(for: .init(path: link))
        #expect(effects.paths == [secret])
        let request = PermissionRequest(sessionID: SessionID(), taskID: TaskID(), toolName: "files.read", effects: effects, normalizedArguments: "", summary: "", allowedLifetimes: [.once])
        #expect(PermissionEngine().evaluate(request, policy: workspace.policy, grants: []) == .ask)
    }
}

@Suite struct ReplaceTextTests {
    func replace(_ path: String, _ find: String, with replacement: String) throws -> ReplaceTextTool.Arguments {
        .init(path: path, find: find, replacement: replacement, expectedDigest: ContentDigest.sha256(try Data(contentsOf: URL(filePath: path))))
    }

    @Test func replacesAfterApprovalAndPreservesPermissions() async throws {
        let workspace = try Workspace()
        let path = try workspace.write("a.txt", "hello world, world\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: path)
        let result = await runTool(ReplaceTextTool(), try replace(path, "world", with: "Minie"), policy: workspace.policy, prompter: ScriptedPrompter([.allow(.once)]))
        #expect(result.status == .completed)
        #expect(try workspace.read("a.txt") == "hello Minie, Minie\n")
        #expect(result.effects.filter { $0.outcome == .applied }.count == 1)
        let permissions = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(permissions == 0o640)
    }

    /// A06: an external edit between approval and apply causes a conflict and no overwrite.
    @Test func externalEditDuringApprovalCausesConflictWithoutOverwrite() async throws {
        let workspace = try Workspace()
        let path = try workspace.write("a.txt", "hello world\n")
        let prompter = EditingPrompter { try? Data("hello world, edited elsewhere\n".utf8).write(to: URL(filePath: path)) }
        let result = await runTool(ReplaceTextTool(), try replace(path, "world", with: "Minie"), policy: workspace.policy, prompter: prompter)
        #expect(result.status == .failed)
        #expect(result.failures.first?.code == .conflict)
        #expect(try workspace.read("a.txt") == "hello world, edited elsewhere\n")
        #expect(result.effects.allSatisfy { $0.outcome != .applied })
    }
}

@Suite struct WorkflowTests {
    @Test func respondKeepsRecentHistoryWithinBudget() async throws {
        let model = FakeModel(contextTokens: 4000, respond: { _ in .text(["ok"]) })
        let history = (0 ..< 40).map { ChatTurn(role: $0 % 2 == 0 ? .user : .assistant, text: "turn \($0) " + String(repeating: "x", count: 300)) }
        let result = await run(WorkflowKind.chat, input: try JSONValue.encode(ChatHandler.Input(history: history)), policy: SessionPolicy(), model: model, text: "latest?")
        #expect(result.status == .completed)
        let prompt = try #require(model.requests.first { $0.templateID == "respond" }?.prompt)
        #expect(prompt.contains("turn 39"))
        #expect(!prompt.contains("turn 0 "))
        #expect(prompt.hasSuffix("latest?"))
    }

    @Test func chunkerCoversEveryLineOnce() {
        let text = (1 ... 50).map { "line \($0)" }.joined(separator: "\n")
        let chunks = Chunker.split(text, maxBytes: 40, firstLine: 1)
        #expect(chunks.first?.lines.lowerBound == 1)
        #expect(chunks.last?.lines.upperBound == 50)
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            #expect(next.lines.lowerBound == previous.lines.upperBound + 1)
        }
        #expect(chunks.map(\.text).joined(separator: "\n") == text)
    }
}


@Suite struct FolderSizeTests {
    @Test func folderInfoReportsTheTotalSizeOfItsContents() async throws {
        let workspace = try Workspace()
        try workspace.write("a.txt", String(repeating: "x", count: 1_000))
        try FileManager.default.createDirectory(atPath: workspace.root + "/sub", withIntermediateDirectories: true)
        try workspace.write("sub/b.txt", String(repeating: "y", count: 2_048))
        let info = try FileInfoTool.info(workspace.root)
        #expect(info.kind == .directory)
        #expect(info.itemCount == 2)
        #expect(info.sizeBytes == 3_048)
        #expect(!info.sizeIsLowerBound)
        #expect(info.summary.contains("containing 2 items, 3 KB in total"), "\(info.summary)")
        let bounded = FileInfoTool.folderSize(workspace.root, limit: 1)
        #expect(bounded.complete == false && bounded.bytes > 0)
    }
}
