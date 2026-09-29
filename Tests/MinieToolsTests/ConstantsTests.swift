import Foundation
import MinieTesting
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieWorkflows

@Suite struct RuntimeConstantsTests {
    // 2026-09-28 07:30:00 UTC = 09:30 CEST.
    static let start = Date(timeIntervalSince1970: 1_790_580_600)

    static func constants(workingDirectory: String, interface: InterfaceKind = .chat) -> RuntimeConstants {
        RuntimeConstants(
            startedAt: start, workingDirectory: workingDirectory, homeDirectory: "/Users/tester",
            timeZone: "Europe/Amsterdam", locale: "en_NL", operatingSystem: "macOS 27.0",
            version: "0.1.0-test", interface: interface, processID: 4242
        )
    }

    @Test func summaryIsOneCompactLine() {
        let constants = Self.constants(workingDirectory: "/work/proj")
        let summary = constants.summary(now: Self.start.addingTimeInterval(12 * 60))
        #expect(summary == "Minie 0.1.0-test chat session started Mon 28 Sep 2026 09:30:00 CEST, running for 12 minutes · working folder (.) /work/proj · home (~) /Users/tester · time zone Europe/Amsterdam · locale en_NL · macOS 27.0")
        #expect(!summary.contains("\n"))
        #expect(constants.runningFor(now: Self.start) == "less than a minute")
        #expect(constants.runningFor(now: Self.start.addingTimeInterval(61)) == "1 minute")
        #expect(constants.runningFor(now: Self.start.addingTimeInterval(2 * 3600 + 5 * 60)) == "2 hours 5 minutes")
    }

    @Test func zoneAbbreviationsAreReadableAcrossRegions() {
        let date = Self.start
        #expect(RuntimeConstants.zoneAbbreviation(TimeZone(identifier: "Europe/Amsterdam")!, at: date, locale: Locale(identifier: "en_US")) == "CEST")
        #expect(RuntimeConstants.zoneAbbreviation(TimeZone(identifier: "America/New_York")!, at: date, locale: Locale(identifier: "en_GB")) == "EDT")
        #expect(RuntimeConstants.zoneAbbreviation(TimeZone(identifier: "Asia/Kathmandu")!, at: date).hasPrefix("GMT+5"))
    }

    @Test func captureRecordsTheProcess() {
        let captured = RuntimeConstants.capture(interface: .cli, version: "x", workingDirectory: "/tmp")
        #expect(captured.processID == getpid())
        #expect(captured.workingDirectory == "/private/tmp" || captured.workingDirectory == "/tmp")
        #expect(!captured.homeDirectory.hasSuffix("/"))
        #expect(captured.operatingSystem.hasPrefix("macOS "))
    }
}

@Suite struct ConstantsReachEveryAgentTests {
    func dispatcher(_ model: FakeModel, constants: RuntimeConstants) -> Dispatcher {
        Dispatcher(environment: RuntimeEnvironment(handlers: Workflows.handlers(), model: model, constants: constants))
    }

    @Test func directChatRepliesKnowTheSession() async throws {
        let workspace = try Workspace()
        let model = FakeModel(reply: "ok")
        let constants = RuntimeConstantsTests.constants(workingDirectory: workspace.root)
        _ = await dispatcher(model, constants: constants).run(
            SessionRequest(text: "When did you start?", rootKind: WorkflowKind.chat, interface: .chat),
            policy: SessionPolicy(interactive: false)
        )
        let instructions = try #require(model.requests.first { $0.templateID == "respond" }?.instructions)
        #expect(instructions.contains("Session: Minie 0.1.0-test chat session started Mon 28 Sep 2026 09:30:00 CEST"))
        #expect(instructions.contains("working folder (.) \(workspace.root)"))
    }

    /// Without a per-request folder, the worker resolves "." from the folder Minie started in.
    @Test func workerUsesTheStartFolderAndSeesTheConstants() async throws {
        let workspace = try Workspace()
        try workspace.write("marker.txt", "x")
        let script = StepModel([])
        let constants = RuntimeConstantsTests.constants(workingDirectory: workspace.root)
        _ = await dispatcher(script.model, constants: constants).run(
            SessionRequest(text: "What files are in this folder?", rootKind: WorkflowKind.chat, interface: .chat),
            policy: SessionPolicy(workspaceRoots: [workspace.root], interactive: false)
        )
        let step = try #require(script.model.requests.first { $0.templateID == "agent.step" }?.prompt)
        #expect(step.hasPrefix("Minie 0.1.0-test chat session started"))
        #expect(step.contains("Current folder (.): \(workspace.root)"))
        #expect(step.contains("marker.txt"), "the orientation listing ran in the start folder")
        #expect(script.model.requests.first { $0.templateID == "chat.reply" }?.instructions.contains("Session: Minie") == true)
    }

    @Test func sessionQuestionsAreAnsweredFromTheFacts() async throws {
        let workspace = try Workspace()
        let script = StepModel([], needsFiles: false)
        let constants = RuntimeConstantsTests.constants(workingDirectory: workspace.root)
        for question in ["When did you start, and which folder are you working in?", "How long have you been running?"] {
            _ = await dispatcher(script.model, constants: constants).run(
                SessionRequest(text: question, rootKind: WorkflowKind.chat, interface: .chat),
                policy: SessionPolicy(workspaceRoots: [workspace.root], interactive: false)
            )
        }
        #expect(script.model.requests.map(\.templateID) == ["think.decide", "respond", "think.decide", "respond"])
        let decide = try #require(script.model.requests.first?.prompt)
        #expect(decide.contains("Session: Minie 0.1.0-test chat session started"), "the thinker sees the session facts the answer needs")
    }

    @Test func summarizeKnowsTheSession() async throws {
        let workspace = try Workspace()
        let path = try workspace.write("notes.md", "hello\n")
        let model = FakeModel(reply: "- hello")
        let constants = RuntimeConstantsTests.constants(workingDirectory: workspace.root)
        _ = await dispatcher(model, constants: constants).run(
            SessionRequest(text: "summarize", rootKind: WorkflowKind.summarize, input: try JSONValue.encode(SummarizeHandler.Input(path: path)), interface: .cli),
            policy: SessionPolicy(workspaceRoots: [workspace.root])
        )
        #expect(model.requests.first?.instructions.contains("Session facts (fixed when Minie started): Minie 0.1.0-test") == true)
        #expect(model.requests.first?.prompt.contains("Minie 0.1.0-test") == false, "constants are trusted instructions, not prompt data")
    }
}
