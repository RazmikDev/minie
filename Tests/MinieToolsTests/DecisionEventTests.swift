import Foundation
import MinieTesting
import Testing
@testable import MinieCore

@Suite struct DecisionEventTests {
    private actor Recorder: EventSink {
        var events: [SessionEvent] = []
        func send(_ event: SessionEvent) async { events.append(event) }
    }

    @Test(arguments: ["Reply", "Lookup", "Stop"])
    func readOnlyRoutesReportOnlyTheSelectedAction(_ expected: String) async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        try workspace.write("launch.md", "Aurora")
        let log = Recorder()
        let model = StepModel([], needsFiles: false)
        let request = switch expected {
        case "Lookup": "Find files containing Aurora"
        case "Stop": "Read https://example.invalid"
        default: "What does CSV stand for?"
        }
        _ = await WorkerChangeTests().ask(request, in: workspace, model: model,
                                         prompter: nil, offline: true, sink: log)
        let events = await log.events
        let routes = events.filter { $0.type == "route" }
        #expect(routes.count == 1)
        guard case .route(let choices, let selected, let reason) = try #require(routes.first).payload else {
            Issue.record("Missing route")
            return
        }
        #expect(selected == expected && choices.contains(selected) && !reason.isEmpty)
        let searches = events.filter { $0.payload == .toolStarted(name: "files.search") }
        #expect(searches.count == (expected == "Lookup" ? 1 : 0))
        if expected == "Stop" {
            #expect(choices == ["Stop"])
            #expect(model.model.requests.isEmpty)
            #expect(!events.contains { $0.type == "toolStarted" })
        }
    }

    @Test(arguments: [false, true])
    func aChangeStartsOnlyAfterApproval(approve: Bool) async throws {
        let workspace = try Workspace()
        defer { try? FileManager.default.removeItem(atPath: workspace.root) }
        try workspace.write("draft.txt", "demo")
        let log = Recorder()
        let model = StepModel([], mayChange: true)
        let result = await WorkerChangeTests().ask("Rename draft.txt to plan.txt", in: workspace, model: model,
                                                   prompter: ScriptedPrompter([approve ? .allow(.once) : .deny]), sink: log)
        let events = await log.events
        let route = try #require(events.first { $0.type == "route" })
        guard case .route(let choices, let selected, let reason) = route.payload else {
            Issue.record("Missing route")
            return
        }
        #expect(choices == ["Reply", "Lookup", "Worker"])
        #expect(selected == "Worker" && !reason.isEmpty)
        let resolved = try #require(events.first { $0.type == "permissionResolved" })
        #expect(route.sequence < resolved.sequence)
        let tools = events.filter { $0.type == "toolStarted" }
        #expect(tools.allSatisfy { $0.toolInvocationID != nil && $0.taskID != nil })
        #expect(tools.count == result.usage.toolCalls)
        let transfers = tools.filter { $0.payload == .toolStarted(name: "files.transfer") }
        #expect(transfers.count == (approve ? 1 : 0))
        #expect(transfers.allSatisfy { $0.sequence > resolved.sequence })
        #expect(model.model.requests.map(\.templateID) == ["think.file"])
    }
}
