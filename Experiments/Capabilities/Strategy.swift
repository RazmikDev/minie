import Foundation
import MinieCore

enum Strategy: String, Decodable, Sendable {
    case intent, capability, goal

    private struct Answer: Decodable { let choice: String }

    private func pick(_ question: String, _ options: [(String, String)], in context: TaskContext) async throws -> String {
        guard !options.isEmpty else { throw TaskFailure(.unsupportedCapability, "No available option.") }
        let menu = options.map { "\($0.0) — \($0.1)" }.joined(separator: "\n")
        let choices = options.map(\.0) + ["skip"]
        let schema = StructuredSchema.object(name: "Decision", properties: [
            .init("choice", .string(choices: choices))
        ])
        let query = ModelRequest(templateID: "selection." + rawValue, instructions: """
            Select one option for the user's actual request. \(question)
            Read means observing a fact. Change means doing something now, even when asked politely.
            "Is it ready?" asks for a read. "Could you turn it on?" asks for a change.
            Choose skip for instructions, hypothetical or prohibited actions, or no suitable option.
            "How do I turn it on myself?" and "Don't turn it on" mean skip.
            \(menu)
            skip — no applicable operation
            """, prompt: "Request: \(context.request.text)", maximumResponseTokens: 48, temperature: 0)
        let answer = try await context.generateStructured(query, schema: schema).decode(Answer.self).choice
        try Wire.send("choice", answer)
        guard choices.contains(answer) else { throw TaskFailure(.invalidStructuredOutput, "Unknown option.") }
        return answer
    }

    private func operation(_ options: [Operation], in context: TaskContext) async throws -> Operation? {
        let id = try await pick("Which operation fits?", options.map { ($0.id, "\($0.mode) · \($0.goal)") }, in: context)
        return options.first { $0.id == id }
    }

    func select(_ catalog: Catalog, in context: TaskContext) async throws -> Operation? {
        switch self {
        case .intent:
            let mode = try await pick("First identify the intent.", [
                ("read", "find out information or check current state"),
                ("change", "take an action or change state now")
            ], in: context)
            guard mode != "skip" else { return nil }
            return try await operation(catalog.publicOps.filter { $0.mode == mode }, in: context)
        case .capability:
            let provider = try await pick("Which tool covers this request?", catalog.tools.map {
                ($0.id, $0.description)
            }, in: context)
            guard let tool = catalog.tools.first(where: { $0.id == provider }) else { return nil }
            return try await operation(tool.operations.filter { $0.produces == nil }, in: context)
        case .goal:
            // No tool names, argument names or API signatures in the first decision.
            var seen = Set<String>()
            let goals = catalog.publicOps.filter { seen.insert($0.goal).inserted }
            let goal = try await pick("What fact or end state does the user want?",
                                      goals.map { ($0.goal, $0.mode) }, in: context)
            let providers = catalog.publicOps.filter { $0.goal == goal }
            if providers.count <= 1 { return providers.first }
            return try await operation(providers, in: context)
        }
    }
}

struct Experiment: TaskHandler {
    let strategy: Strategy
    let catalog: Catalog
    var kind: TaskKind { TaskKind("capabilities") }
    let retrySafety = RetrySafety.requiresReconciliation

    /// A typed dependency tree shared by all three strategies. Resolve every literal
    /// before making any calls, including when a later argument is missing.
    struct Plan {
        let op: Operation
        var literals = [String: String]()
        var dependencies = [String: Plan]()
    }

    private func plan(_ op: Operation, for request: String, ancestors: Set<String> = []) throws -> Plan {
        guard ancestors.count < 4, !ancestors.contains(op.id) else {
            throw TaskFailure(.invalidInput, "Cyclic or too deep.")
        }
        var result = Plan(op: op)
        for input in op.inputs {
            if let values = input.values {
                let hits = values.filter { value in
                    let escaped = NSRegularExpression.escapedPattern(for: value)
                    return request.range(of: #"(?<![\w./-])"# + escaped + #"(?![\w/-]|\.\w)"#,
                                         options: [.regularExpression, .caseInsensitive]) != nil
                }
                guard hits.count == 1 else {
                    throw TaskFailure(.invalidInput, "Need one \(input.name).")
                }
                result.literals[input.name] = hits[0]
            } else if let type = input.needs {
                let providers = catalog.all.values.filter { $0.produces == type && !$0.changes }
                guard providers.count == 1, let provider = providers.first else {
                    throw TaskFailure(.invalidInput, "Need one source for \(type).")
                }
                result.dependencies[input.name] = try plan(provider, for: request, ancestors: ancestors.union([op.id]))
            }
        }
        return result
    }

    private func invoke(_ op: Operation, _ args: [String: String], in context: TaskContext) async throws -> String {
        let call = Call(id: op.id, args: args)
        if let native = try await NativeFiles.run(call, in: context) {
            try Wire.send("native", call)
            return native
        }
        return try await context.invoke(RemoteOperation(op: op), call).value
    }

    private func execute(_ plan: Plan, in context: TaskContext) async throws -> String {
        var args = plan.literals
        for key in plan.dependencies.keys.sorted() {
            if let dependency = plan.dependencies[key] {
                args[key] = try await execute(dependency, in: context)
            }
        }
        let value = try await invoke(plan.op, args, in: context)
        guard let check = plan.op.check, let read = catalog.all[check.read] else { return value }
        let keys = Set(read.inputs.map(\.name))
        let observed = try await invoke(read, args.filter { keys.contains($0.key) }, in: context)
        guard observed == check.equals else {
            throw TaskFailure(.effectUnknown, "Readback did not confirm the requested state.")
        }
        return observed
    }

    func run(_ context: TaskContext) async throws -> TaskResult {
        guard let op = try await strategy.select(catalog, in: context) else {
            throw TaskFailure(.unsupportedCapability, "No action selected.")
        }
        try Wire.send("selected", op.id)
        let plan = try plan(op, for: context.request.text)
        let value = try await execute(plan, in: context)
        return .completed(.text(value))
    }
}
