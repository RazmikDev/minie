import Foundation
import MinieCore

struct Planner: TaskHandler {
    let input: Request
    var kind: TaskKind { TaskKind("adaptive") }
    let retrySafety = RetrySafety.requiresReconciliation

    struct Plan: Decodable { let steps: [String] }

    private func select(_ machine: Machine, single: Bool, feedback: String, context: TaskContext) async throws -> Plan {
        if input.mode == .contract && !single { return try await contract(machine, in: context) }
        let options = machine.options.map(\.label)
        let schema = StructuredSchema.object(name: "Plan", properties: [
            .init("steps", .array(of: .string(choices: options), minItems: 1, maxItems: single ? 1 : 8))
        ])
        let fields = input.fields.map { "\($0.name) (\($0.source)): \($0.description)" }
        let actions = input.actions.map { "apply \($0.name): \($0.description) (sets \($0.field) to \($0.value))" }
        let direction = single
            ? "Choose ONLY the next operation. You will see its result before you choose again."
            : "Give the shortest complete sequence of operations you can. If you need observations first, emit a partial sequence."
        let prompt = ModelRequest(templateID: single ? "adaptive.next" : "adaptive.plan", instructions: """
            You control a collection of records. \(direction)
            Start from the remaining records. Never repeat work already done. Use only requested filters.
            Filter by id for a named record. Each where keeps matching records. Apply all conditions before ranking.
            A number before a superlative specifies the number of results. Use it for ranking only.
            maximum/minimum retain ties. top/bottom retain the specified number. inspect reads data without filtering.
            Finish with exactly one of show (return values), sum, count, apply (change one record), or stop.
            For a conditional change filter by the condition, then apply. The executor stops unless one record matches.
            Use stop for instructions, prohibitions, ambiguity or unsupported requests.
            Example complete sequences in a different catalog:
            "What is bluebird's speed?" → where id = bluebird, show speed
            "Which red vehicle is fastest?" → where color = red, maximum speed, show id
            "Total cost of the 2 slowest vehicles" → bottom 2 by speed, sum cost
            "If swift is idle, start it" → where id = swift, where state = idle, apply start
            "How can I start swift myself?" → stop
            """, prompt: """
            Catalog: \(input.description)
            id: the name of the record
            \((fields + actions).joined(separator: "\n"))
            \(machine.observation)
            \(feedback)
            Allowed operations: \(options.joined(separator: " | "))
            Request: \(input.request)
            """, maximumResponseTokens: 1024, temperature: 0)
        return try await context.generateStructured(prompt, schema: schema).decode(Plan.self)
    }

    func run(_ context: TaskContext) async throws -> TaskResult {
        var machine = Machine(input)
        var feedback = ""
        for turn in 0..<6 {
            let single = input.mode == .step || !feedback.isEmpty
            let plan: Plan
            do {
                plan = try await select(machine, single: single, feedback: feedback, context: context)
            } catch let error as TaskFailure where error.code == .invalidStructuredOutput && !single && turn == 0 {
                try Wire.send("repair", "invalid structured plan")
                feedback = "Return just one valid next step."
                continue
            }
            try Wire.send("plan", plan.steps)
            let menu = machine.options
            let steps = plan.steps.compactMap { choice in menu.first { $0.label == choice } }
            // Validate the entire sequence before any effect. A malformed batch
            // gets a narrower decision, never a partial execution of a change.
            guard steps.count == plan.steps.count, (1...(single ? 1 : 8)).contains(steps.count),
                  Set(plan.steps).count == steps.count, !steps.dropLast().contains(where: \.terminal),
                  !steps.indices.contains(where: { i in steps[..<i].contains { steps[i].conflicts(with: $0) } }) else {
                if single { throw TaskFailure(.invalidStructuredOutput, "Invalid next step.") }
                feedback = "Previous plan invalid. Choose one operation without contradictions, duplicates or steps after a terminal."
                try Wire.send("repair", "invalid sequence")
                continue
            }
            for step in steps {
                if let answer = try await machine.run(step, in: context) {
                    try Wire.send("answer", answer)
                    return .completed(.text(answer.op))
                }
            }
            feedback = "The result is incomplete. Continue with the next operation on the remaining records."
        }
        throw TaskFailure(.budgetExceeded, "Decision budget exhausted.")
    }
}
