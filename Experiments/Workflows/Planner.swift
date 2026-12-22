import Foundation
import MinieCore

struct Proposal: Codable, Equatable, Sendable {
    let intent: String
    let route: String
    let condition: String
    var description: String { "intent=\(intent), route=\(route), condition=\(condition)" }
}

/// Scope this cache to a single question. Share the actual decision, including
/// failures and cost, across policies. Each policy executes on a new host state.
actor Samples {
    private struct Key: Hashable {
        let request: ModelRequest
        let schema: StructuredSchema
    }
    private struct Sample {
        let ms: Double
        let value: JSONValue?
        let error: TaskFailure?
    }
    private struct Event: Encodable {
        let stage: String
        let ms: Double
        let cached: Bool
        let value: JSONValue?
        let error: String?
    }
    private var seen = [Key: Sample]()

    func ask<T: Decodable & Sendable>(_ stage: String, _ schema: StructuredSchema, _ instructions: String,
                                      _ prompt: String, in context: TaskContext) async throws -> T {
        let request = ModelRequest(templateID: "workflow." + stage, instructions: instructions,
                                   prompt: prompt, maximumResponseTokens: 1024, temperature: 0)
        let key = Key(request: request, schema: schema)
        let cached = seen[key] != nil
        if !cached {
            let start = ContinuousClock.now
            var value: JSONValue?
            var error: TaskFailure?
            do {
                value = try await context.generateStructured(request, schema: schema)
            } catch let failure as TaskFailure {
                error = failure
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure {
                error = TaskFailure(.invalidStructuredOutput, String(describing: failure))
            }
            let elapsed = (ContinuousClock.now - start).components
            let ms = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            seen[key] = Sample(ms: ms, value: value, error: error)
        }
        guard let sample = seen[key] else { throw TaskFailure(.invalidInput, "Missing sample.") }
        try Wire.send("generation", Event(stage: stage, ms: sample.ms, cached: cached,
                                         value: sample.value, error: sample.error?.description))
        if let failure = sample.error { throw failure }
        guard let value = sample.value else { throw TaskFailure(.invalidStructuredOutput, "No output.") }
        return try value.decode(T.self)
    }
}

struct Planner {
    let routes: Routes
    let samples: Samples
    let context: TaskContext

    private let intents = ["fact", "change", "guide", "explain", "decline"]
    private var conditions: [String] { ["none"] + routes.conditions }
    private var request: String { context.request.text }
    private var menu: String {
        routes.choices.map { path in
            let steps = path.ops.map(\.goal).joined(separator: " then ")
            return "\(path.id) [\(path.terminal.changes ? "change" : "fact")] \(steps)"
        }.joined(separator: "\n")
    }
    private var definitions: String {
        """
        fact = inspect or look up a current fact. change = perform an action now, even if phrased politely.
        guide = teach the user how to do it themselves. explain = describe what it means or what would happen.
        decline = prohibited, unsupported, ambiguous or missing target. Only fact and change use tools.
        """
    }

    func compose(repair: String? = nil) async throws -> Proposal {
        let schema = StructuredSchema.object(name: "Plan", properties: [
            .init("intent", .string(choices: intents)),
            .init("route", .string(choices: ["none"] + routes.choices.map(\.id))),
            .init("condition", .string(choices: conditions))
        ])
        return try await samples.ask(repair == nil ? "plan" : "repair", schema, """
            Map the request to exactly one workflow. Each > passes the previous result to the next tool.
            \(definitions)
            For guide, explain or decline, set route and condition to none. Never substitute another action.
            Condition is an explicit prerequisite on a change, otherwise none. Preserve the state the user requires
            BEFORE the action. Never use the desired result as a condition.
            "How can I enable it?" means guide. "What would enabling it do?" means explain.
            "Is it enabled?" means fact. "Would you enable it?" means change. "Don't enable it" means decline.
            """, """
            Available workflows for the named input:
            \(menu)
            Conditions: \(conditions.joined(separator: " | "))
            \(repair ?? "")
            Request: \(request)
            """, in: context)
    }

    struct Review: Decodable, Sendable { let verdict: String }
    func critique(_ plan: Proposal) async throws -> [String] {
        let criticisms = [
            "wrong intent": "Check if the user wants information, execution, guidance, explanation or no action.",
            "wrong workflow": "Recheck the source, target and final operation against the request.",
            "wrong prerequisite": "Check the necessary condition before the change, including any omitted condition.",
            "unsupported": "The requested operation or a unique input may be unavailable. Do not substitute."
        ]
        let schema = StructuredSchema.object(name: "Review", properties: [
            .init("verdict", .string(choices: ["accept"] + criticisms.keys.sorted()))
        ])
        let review: Review = try await samples.ask("review", schema, """
            Audit a proposed workflow. Accept only if it matches all parts of the request, including the condition.
            Reject unrequested changes, a different outcome or failing to act on a clear executable request.
            \(definitions)
            Guide, explain and decline require route none and condition none.
            """, """
            Workflows:
            \(menu)
            Allowed prerequisites: \(conditions.joined(separator: " | "))
            Request: \(request)
            Proposed plan: \(plan.description)
            """, in: context)
        if review.verdict == "accept" { return [] }
        return [criticisms[review.verdict] ?? "Unknown verdict."]
    }

    struct Requirements: Decodable, Sendable {
        let purpose: String
        let source: String
        let outcome: String
        let prerequisite: String
    }

    /// Independent extraction sees no plan, route sequences, tool state or review.
    func extract() async throws -> Requirements {
        let sources = Set(routes.choices.map { $0.ops[0].id }).sorted()
        let outcomes = Set(routes.choices.map { $0.terminal.id }).sorted()
        let ops = routes.choices.flatMap(\.ops)
        let meanings = Set(ops.map { "\($0.id) — \($0.goal)" }).sorted().joined(separator: "\n")
        let schema = StructuredSchema.object(name: "Needs", properties: [
            .init("purpose", .string(choices: intents)),
            .init("source", .string(choices: ["none"] + sources)),
            .init("outcome", .string(choices: ["none"] + outcomes)),
            .init("prerequisite", .string(choices: conditions))
        ])
        return try await samples.ask("requirements", schema, """
            Extract the user's requirements independently. First decide what kind of help the user wants.
            \(definitions)
            For guide, explain and decline all other fields are none. Otherwise select the first operation on
            the named input and the final requested result or action. For a direct operation both are the same.
            Record only an explicitly required prior state for a change, otherwise none.
            """, """
            Available meanings:
            \(meanings)
            Input operations: \(sources.joined(separator: ", "))
            Final operations: \(outcomes.joined(separator: ", "))
            Prerequisites: \(conditions.joined(separator: " | "))
            Request: \(request)
            """, in: context)
    }

    func compare(_ plan: Proposal, _ needs: Requirements) -> [String] {
        let path = routes.choices.first { $0.id == plan.route }
        var issues = [String]()
        if plan.intent != needs.purpose { issues.append("Independent intent is \(needs.purpose).") }
        if (path?.ops.first?.id ?? "none") != needs.source { issues.append("Expected source \(needs.source).") }
        if (path?.terminal.id ?? "none") != needs.outcome { issues.append("Expected outcome \(needs.outcome).") }
        if plan.condition != needs.prerequisite { issues.append("Expected condition \(needs.prerequisite).") }
        return issues
    }
}
