import Foundation
import MinieCore

struct Workflow: TaskHandler {
    let catalog: Catalog
    let routes: Routes
    let samples: Samples
    let mode: String
    // Used only by the separately reported fault-injection and executor tests.
    let injected: Proposal?

    var kind: TaskKind { TaskKind("workflow") }
    let retrySafety = RetrySafety.requiresReconciliation

    private func invoke(_ op: Operation, _ argument: String, _ context: TaskContext) async throws -> String {
        let call = Call(id: op.id, args: [op.inputs[0].name: argument])
        return try await context.invoke(RemoteOperation(op: op), call).value
    }

    private func execute(_ plan: Proposal, _ context: TaskContext) async throws -> String {
        guard plan.route != "none" else { return "" }
        guard let route = routes.choices.first(where: { $0.id == plan.route }) else {
            throw TaskFailure(.invalidInput, "No route.")
        }
        var input = route.seed
        for op in route.ops.dropLast() {
            input = try await invoke(op, input, context)
        }
        let terminal = route.terminal
        guard let check = terminal.check else { return try await invoke(terminal, input, context) }
        if plan.condition != "none" {
            guard let predicate = routes.guardCheck(plan.condition, for: route),
                  let probe = catalog.all[predicate.read] else {
                throw TaskFailure(.invalidInput, "No guard operation.")
            }
            guard try await invoke(probe, input, context) == predicate.equals else { return "" }
        }
        guard let read = catalog.all[check.read] else { throw TaskFailure(.invalidInput, "Missing readback.") }
        guard try await invoke(read, input, context) != check.equals else { return "" }
        _ = try await invoke(terminal, input, context)
        let result = try await invoke(read, input, context)
        guard result == check.equals else { throw TaskFailure(.effectUnknown, "Readback failed.") }
        return result
    }

    func run(_ context: TaskContext) async throws -> TaskResult {
        let planner = Planner(routes: routes, samples: samples, context: context)
        let policy = mode.components(separatedBy: "+")[0]
        let original: Proposal
        if let injected { original = injected } else { original = try await planner.compose() }
        try Wire.send("initial", original)

        let needs = policy == "blind" ? try await planner.extract() : nil
        func verify(_ proposal: Proposal) async throws -> [String] {
            var issues = routes.issues(proposal)
            if let needs { issues += planner.compare(proposal, needs) }
            if policy == "self" { issues += try await planner.critique(proposal) }
            return issues
        }

        let checks = try await verify(original)
        try Wire.send("checks", checks)
        var final = original
        var remaining = checks
        if !checks.isEmpty && mode.hasSuffix("+repair") {
            final = try await planner.compose(repair: """
                Revise this rejected plan once: \(original.description)
                Feedback: \(checks.joined(separator: " "))
                Use the original request to resolve any disagreement. Preserve every requirement.
                """)
            if final != original { remaining = try await verify(final) }
        }
        try Wire.send("final", final)
        try Wire.send("remaining", remaining)
        guard remaining.isEmpty else { throw TaskFailure(.invalidInput, "Plan rejected before execution.") }
        return .completed(.text(try await execute(final, context)))
    }
}
