import Foundation
import MinieCore

extension Planner {
    /// One final result, a conjunction of filters and an optional ranking.
    /// Compile these into the same validated plan as the open sequence.
    private struct Contract: Decodable {
        let outcome: String
        let predicates: [String]
        let ranking: String
    }

    func contract(_ machine: Machine, in context: TaskContext) async throws -> Plan {
        var outcomes = [String](), predicates = [String](), ranks = ["all"]
        for step in machine.options {
            switch step {
            case .filter: predicates.append(step.label)
            case .rank: ranks.append(step.label)
            default: outcomes.append(step.label)
            }
        }
        let schema = StructuredSchema.object(name: "Request", properties: [
            .init("outcome", .string(choices: outcomes)),
            .init("predicates", .array(of: .string(choices: predicates), minItems: 0, maxItems: 6)),
            .init("ranking", .string(choices: ranks))
        ])
        let fields = input.fields.map { "\($0.name) (\($0.source)): \($0.description)" }
        let actions = input.actions.map { "apply \($0.name): \($0.description) (sets \($0.field) to \($0.value))" }
        let request = ModelRequest(templateID: "adaptive.contract", instructions: """
            Translate a request about records into three fields.
            outcome: one requested result. Which item means show id. How many records means count.
            A combined numeric total means sum. A change means apply. For advice, prohibitions, ambiguity or
            unsupported operations choose stop. Use inspect only to read a table if more information is needed.
            predicates: only the requested filters. Keep every condition including any named id. Empty array for all records.
            ranking: all unless explicitly comparing extremes. Apply ranking after filtering.
            Examples in another catalog:
            "What is bluebird's speed?" → show speed, [where id = bluebird], all
            "Which red vehicle is fastest?" → show id, [where color = red], maximum speed
            "Total cost of the 2 slowest vehicles" → sum cost, [], bottom 2 by speed
            "If swift is idle, start it" → apply start, [where id = swift, where state = idle], all
            "How can I start swift myself?" → stop, [], all
            """, prompt: """
            Catalog: \(input.description)
            id: the name of the record
            \((fields + actions).joined(separator: "\n"))
            Allowed outcomes: \(outcomes.joined(separator: " | "))
            Allowed predicates: \(predicates.joined(separator: " | "))
            Allowed rankings: \(ranks.joined(separator: " | "))
            Request: \(input.request)
            """, maximumResponseTokens: 1024, temperature: 0)
        let result = try await context.generateStructured(request, schema: schema).decode(Contract.self)
        let rank = result.ranking == "all" ? [] : [result.ranking]
        return Plan(steps: result.predicates + rank + [result.outcome])
    }
}
