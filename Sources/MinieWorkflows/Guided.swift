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

    var namedSubtasks: [String] { Self.distinct(subtasks, limit: Self.maxSubtasks) }

    /// Non-empty subtasks, each once (case-insensitively), in order: a repeated subtask would do the same work twice.
    static func distinct(_ subtasks: [String], limit: Int) -> [String] {
        var seen = Set<String>()
        return Array(subtasks.map(\.trimmed).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.prefix(limit))
    }

    /// Only the offered tools are choices: the read-only variant omits the change tools and their fields, which
    /// saves schema tokens on every round and removes the "offered but forbidden" contradiction for the small model.
    static func schema(tools: [AgentTool], mayChange: Bool) -> StructuredSchema {
        makeSchema(tools: tools, mayChange: mayChange && tools.contains(where: \.changesFiles))
    }

    private static func makeSchema(tools: [AgentTool], mayChange: Bool) -> StructuredSchema {
        var call: [StructuredSchema.Property] = [
            .init("tool", .string(choices: tools.map(\.rawValue)), description: "Tool to run."),
            .init("path", .string(), description: "File or folder path (. is the current folder, ~ the home folder). Empty for tools without a path."),
            .init("query", .string(), description: "Search text, date phrase, 'staged' for git_diff, 'from line N' to continue a truncated read_file, or the web address for fetch_url and open_page. Empty if not needed."),
            .init("command", .array(of: .string(), maxItems: 12), description: "For run_command only: the program and its arguments as separate items, e.g. [\"swift\", \"--version\"], or one item with a whole shell command line when it needs pipes, redirects or &&, e.g. [\"ls Sources | wc -l\"]. Empty otherwise."),
        ]
        if mayChange {
            call += [
                .init("destination", .string(), description: "For move and copy only: the new path. Empty otherwise."),
                .init("content", .string(), description: "For create_file: the full file text, or empty to write it in a separate step. For replace_text: the replacement text. For append_text: the text to add. Empty otherwise."),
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

/// The thinker's verdict on the latest message (`think.decide`): which action, and the self-contained task. For
/// `tools` the thinker then asks the `ToolsSelector` for names and writes the calls itself (`LookupCalls`).
struct ThinkerVerdict: Codable, Hashable, Sendable {
    @Default var thought: String
    @Default var action: Decision.Kind
    /// For `tools` and `worker`: the self-contained task.
    @Default var goal: String
    /// The model's reading of whether the message asks Minie to create, change, move, copy or run something on
    /// this Mac. It catches requests the change-verb rule misses ("add a hello world message there").
    @Default var changesMac: Bool

    enum CodingKeys: String, CodingKey {
        case thought, action, goal
        case changesMac = "changes_mac"
    }

    var thoughtText: String { thought.trimmed }

    static let schema = StructuredSchema.object(name: "ThinkerDecision", description: "How to handle the latest message.", properties: [
        .init("thought", .string(), description: "One short sentence: what the user needs and how to get it."),
        .init("action", .string(choices: Decision.Kind.allCases.map(\.rawValue)), description: "respond to answer now, tools for a few read-only lookups, worker for everything else."),
        .init("goal", .string(), description: "For tools and worker: the self-contained task, with exact names and paths. Empty for respond."),
        .init("changes_mac", .boolean(), description: "True only if the user asks Minie to make a change: create, edit, move, copy, delete or run something. Questions about changes that already happened (Git changes, what changed) are false."),
    ])
}

/// One tool group's pick for a query (`tools.pick`): names only.
struct ToolPick: Codable, Hashable, Sendable {
    @Default var tools: LossyArray<AgentTool>

    /// The group's own tools that were picked, in declaration order.
    func picked(from group: ToolGroup) -> [AgentTool] {
        let chosen = Set(tools.elements)
        return group.tools.filter(chosen.contains)
    }

    static func schema(for group: ToolGroup) -> StructuredSchema {
        .object(name: "ToolPick", description: "Which of these tools the query needs.", properties: [
            .init("tools", .array(of: .string(choices: group.tools.map(\.rawValue)), maxItems: group.tools.count), description: "The tools needed; empty if none of them helps."),
        ])
    }
}

/// The thinker's read-only calls for the chat's tools path (`think.calls`), limited to the approved tools.
struct LookupCalls: Codable, Hashable, Sendable {
    @Default var calls: LossyArray<ToolCall>

    static let maxCalls = 3

    func runnable(among tools: [AgentTool]) -> [ToolCall] {
        Array(calls.elements.filter { tools.contains($0.tool) }.compactMap { $0.validated() }.prefix(Self.maxCalls))
    }

    static func schema(tools: [AgentTool]) -> StructuredSchema {
        .object(name: "Lookup", description: "The read-only calls to make.", properties: [
            .init("calls", .array(of: .object(name: "LookupCall", properties: [
                .init("tool", .string(choices: tools.map(\.rawValue)), description: "Tool to run."),
                .init("path", .string(), description: "File or folder path exactly as in the listing (. is the current folder, ~ the home folder)."),
                .init("query", .string(), description: "Search text naming what to find, a date phrase, or 'staged' for git_diff. Empty if not needed."),
            ]), maxItems: maxCalls), description: "Up to 3 independent calls with concrete arguments."),
        ])
    }
}

/// The thinker's review of one selected tool (`think.review`).
struct ReviewVerdict: Codable, Hashable, Sendable {
    @Default var approve: Bool
    @Default var reason: String

    static let schema = StructuredSchema.object(name: "Review", description: "Approve or reject one selected tool.", properties: [
        .init("approve", .boolean(), description: "True if the tool directly helps with the task and is not redundant with the approved ones."),
        .init("reason", .string(), description: "A few words why."),
    ])
}

/// The remaining subtasks when the worker's memory runs short (`worker.plan`).
struct PlanOutput: Codable, Hashable, Sendable {
    @Default var subtasks: [String]

    var namedSubtasks: [String] { WorkerStep.distinct(subtasks, limit: WorkerStep.maxSubtasks) }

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
