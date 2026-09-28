import Foundation
import MinieCore

// The typed shape of every guided generation, next to the schema that produces it. Handlers decode the model's
// JSON into these and never read keys by hand; fields the model may omit take their defaults, and a malformed
// element in a list is dropped rather than discarding the whole answer (`LossyArray`).

/// One reason–act round of the worker (`agent.step`).
struct WorkerStep: Codable, Hashable, Sendable {
    enum Action: String, Codable, Sendable, CaseIterable, DefaultValue {
        case callTools = "call_tools"
        case split
        case answer

        static var defaultValue: Action { .callTools }
    }

    static let maxParallelCalls = 3
    static let maxSubtasks = 3

    /// One short, user-visible sentence; the answer itself when `action` is `answer`.
    @Default var thought: String
    @Default var action: Action
    @Default var calls: LossyArray<ToolCall>
    @Default var subtasks: [String]

    var thoughtText: String { thought.trimmed }

    /// Runnable calls in the order given, at most `maxParallelCalls`.
    var runnableCalls: [ToolCall] {
        Array(calls.elements.compactMap { $0.validated() }.prefix(Self.maxParallelCalls))
    }

    var namedSubtasks: [String] {
        Array(subtasks.map(\.trimmed).filter { !$0.isEmpty }.prefix(Self.maxSubtasks))
    }

    /// The read-only variant omits the change tools and their fields, which saves schema tokens on every round
    /// and removes the "offered but forbidden" contradiction for the small model.
    static func schema(mayChange: Bool) -> StructuredSchema {
        mayChange ? fullSchema : readOnlySchema
    }

    private static let fullSchema = makeSchema(mayChange: true)
    private static let readOnlySchema = makeSchema(mayChange: false)

    private static func makeSchema(mayChange: Bool) -> StructuredSchema {
        var call: [StructuredSchema.Property] = [
            .init("tool", .string(choices: AgentTool.offered(mayChange: mayChange).map(\.rawValue)), description: "Tool to run."),
            .init("path", .string(), description: "File or folder path (. is the current folder, ~ the home folder). Empty for tools without a path."),
            .init("query", .string(), description: "Search text, date phrase, 'staged' for git_diff, or 'from line N' to continue a truncated read_file. Empty if not needed."),
            .init("command", .array(of: .string(), maxItems: 12), description: "For run_command only: the program and its arguments as separate items, e.g. [\"swift\", \"--version\"]. Empty otherwise."),
        ]
        if mayChange {
            call += [
                .init("destination", .string(), description: "For move and copy only: the new path. Empty otherwise."),
                .init("content", .string(), description: "For create_file: the full file text, or empty to write it in a separate step. For replace_text: the replacement text. Empty otherwise."),
            ]
        }
        return .object(name: "AgentStep", description: "Reasoning and the next action.", properties: [
            .init("thought", .string(), description: "One short sentence: what is known so far and what to do next. When answering, state the answer itself."),
            .init("action", .string(choices: Action.allCases.map(\.rawValue)), description: "call_tools to gather more information, split to hand independent parts to fresh workers, answer when enough is known."),
            .init("calls", .array(of: .object(name: "ToolCall", properties: call), description: "Independent tool calls to run now, in parallel. Empty when answering.", maxItems: maxParallelCalls)),
            .init("subtasks", .array(of: .string(), maxItems: maxSubtasks), description: "For split only: up to 3 self-contained subtasks. Empty otherwise."),
        ])
    }
}

/// The thinker's verdict on the latest message (`think.decide`).
struct ThinkerVerdict: Codable, Hashable, Sendable {
    @Default var thought: String
    @Default var action: Decision.Kind
    /// For `quick`: the read-only calls to run. Mutating tools are not in the schema; any that slip through are refused.
    @Default var calls: LossyArray<ToolCall>
    /// For `delegate`: the self-contained task for the worker.
    @Default var goal: String

    var thoughtText: String { thought.trimmed }

    var quickCalls: [ToolCall] {
        Array(calls.elements.filter { AgentTool.quickLookupTools.contains($0.tool) }.compactMap { $0.validated() }.prefix(WorkerStep.maxParallelCalls))
    }

    static let schema = StructuredSchema.object(name: "ThinkerDecision", description: "How to handle the latest message.", properties: [
        .init("thought", .string(), description: "One short sentence: what the user needs and how to get it."),
        .init("action", .string(choices: Decision.Kind.allCases.map(\.rawValue)), description: "respond to answer now, quick for up to three read-only tool calls, delegate for a worker."),
        .init("calls", .array(of: .object(name: "QuickCall", properties: [
            .init("tool", .string(choices: AgentTool.quickLookupTools.map(\.rawValue)), description: "Tool to run."),
            .init("path", .string(), description: "File or folder path (. is the current folder, ~ the home folder)."),
            .init("query", .string(), description: "Search text, or 'staged' for git_diff. Empty if not needed."),
        ]), maxItems: WorkerStep.maxParallelCalls), description: "For quick only: independent read-only calls. Empty otherwise."),
        .init("goal", .string(), description: "For delegate only: the self-contained task for the worker. Empty otherwise."),
    ])
}

/// The remaining subtasks when the worker's memory runs short (`worker.plan`).
struct PlanOutput: Codable, Hashable, Sendable {
    @Default var subtasks: [String]

    var namedSubtasks: [String] {
        Array(subtasks.map(\.trimmed).filter { !$0.isEmpty }.prefix(WorkerStep.maxSubtasks))
    }

    static let schema = StructuredSchema.object(name: "Plan", properties: [
        .init("subtasks", .array(of: .string(), maxItems: WorkerStep.maxSubtasks), description: "Self-contained subtasks still to do; empty if none."),
    ])
}

/// Facts an extraction subagent kept from one large text (`worker.extract`).
struct ExtractOutput: Codable, Hashable, Sendable {
    struct Fact: Codable, Hashable, Sendable {
        var fact: String
        var line: Int?
    }

    var relevant: Bool?
    @Default var facts: LossyArray<Fact>

    /// The findings, attributed to `source` with `:Lnn` when a line is given.
    func extract(source: String) -> Extract {
        let findings = facts.elements.prefix(Extract.maxFacts).compactMap { item -> Finding? in
            let text = item.fact.trimmed
            guard !text.isEmpty else { return nil }
            let line = item.line.flatMap { $0 > 0 ? $0 : nil }
            return Finding(text, source: line.map { "\(source):L\($0)" } ?? source)
        }
        return Extract(relevant: relevant ?? !findings.isEmpty, facts: findings)
    }

    static let schema = StructuredSchema.object(name: "Extract", description: "Facts from the text that help the goal.", properties: [
        .init("relevant", .boolean(), description: "Whether the text contains anything that helps the goal."),
        .init("facts", .array(of: .object(name: "Fact", properties: [
            .init("fact", .string(), description: "One short fact, quoting exact names, values and paths."),
            .init("line", .integer(), description: "Line number the fact comes from, if the text shows one.", isOptional: true),
        ]), maxItems: Extract.maxFacts), description: "At most 8 facts, most important first. Empty if nothing is relevant."),
    ])
}
