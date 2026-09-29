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
            .init("query", .string(), description: "Search text, date phrase, 'from line N' to continue a truncated read_file, or the web address for fetch_url and open_page. Empty if not needed."),
            .init("command", .array(of: .string(), maxItems: 12), description: "For run_command only: the program and its arguments as separate items, e.g. [\"git\", \"status\"] or [\"swift\", \"--version\"], or one item with a whole shell command line when it needs pipes, redirects or &&, e.g. [\"ls Sources | wc -l\"]. Empty otherwise."),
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

/// The thinker's verdict on the latest message (`think.decide`): the response strategy, and the self-contained
/// task. For `tools` the thinker then writes the calls itself (`LookupCalls`).
///
/// Properties are generated in schema order, so what comes before `action` is the thinking it rests on: what the
/// user needs, what the conversation and earlier results already establish, and what is still missing on this
/// Mac. Only then is the change intent settled and the action chosen. With one sentence on "what the user needs",
/// the thinker answered "are you sure?" by repeating a date it had never checked. Last comes `think_more`: whether
/// the pass is sure, or wants another look with this thinking in front of it.
struct ThinkerVerdict: Codable, Hashable, Sendable {
    /// What the user needs now, with exact names, paths and dates.
    @Default var needs: String
    /// What the conversation and the results of earlier work already establish about it.
    @Default var known: String
    /// What must still be looked at or done on this Mac.
    @Default var missing: String
    /// The model's reading of whether the message asks Minie to create, change, move, copy, delete or run
    /// something on this Mac.
    @Default var changesMac: Bool
    @Default var action: Decision.Kind
    /// The self-contained task; the thinker uses it for `tools` and `worker`.
    @Default var goal: String
    /// The model is not yet sure and wants another pass that sees this one.
    @Default var thinkMore: Bool

    enum CodingKeys: String, CodingKey {
        case needs, known, missing, action, goal
        case changesMac = "changes_mac"
        case thinkMore = "think_more"
    }

    /// The action once the one constraint is applied: a change to this Mac needs a worker, since neither a direct
    /// answer nor a read-only lookup can make one, and a direct answer to a change request invites the model to
    /// claim it was done.
    var effectiveAction: Decision.Kind { changesMac ? .worker : action }

    /// The pass as the next pass reads it.
    var rendered: String {
        "Needs: \(needs.singleLine) Known: \(known.singleLine) Missing: \(missing.singleLine) "
            + "Action: \(action.rawValue)\(changesMac ? ", a change on the Mac" : ""). Goal: \(goal.singleLine)"
    }

    /// The reasoning as the progress log shows it: the need and what is missing (when something is).
    var thoughtText: String {
        [needs, missing].map(\.trimmed).filter { !$0.isEmpty && !$0.lowercased().hasPrefix("nothing") }.joined(separator: " ")
    }

    static let schema = StructuredSchema.object(name: "ThinkerDecision", description: "How Minie handles the latest message.", properties: [
        .init("needs", .string(), description: "One sentence: what the user needs now. Name exact names, paths and dates only when the message is about them (then a date, never \"yesterday\")."),
        .init("known", .string(), description: "One sentence: what the conversation and the results of earlier work already establish about it, or \"nothing\". Claims from replies that never checked the Mac do not count."),
        .init("missing", .string(), description: "One sentence: what must still be looked at or done on this Mac to answer, Minie's own tools and what this session allows included, or \"nothing\" when the answer is complete without touching the Mac."),
        .init("changes_mac", .boolean(), description: "True only if the user asks Minie to make a change: create, edit, move, copy, delete or run something. Questions about changes that already happened (Git changes, what changed) are false."),
        .init("action", .string(choices: Decision.Kind.allCases.map(\.rawValue)), description: "respond when nothing is missing; tools when one to three independent read-only lookups supply it; worker for everything else (several dependent steps, a search through many files, a change, a command, a web page)."),
        .init("goal", .string(), description: "The self-contained task: what to find out or do now, written for an agent that cannot see the conversation. It asks for exactly what the user asked, no narrower and no wider: the names, paths and dates the message refers to, written out, and no date limit, file or condition the user did not ask for. Write it for every action."),
        .init("think_more", .boolean(), description: "True only if you are not sure this is the right action and another look would change it: the message is ambiguous, refers to something you have not pinned down, or the earlier thinking shown missed something. False when it is clear, as for greetings, thanks and plain requests."),
    ])
}

/// The `ToolsSelector`'s pick for a task (`tools.select`): names only, out of the tools offered.
struct ToolSelectionOutput: Codable, Hashable, Sendable {
    @Default var tools: LossyArray<AgentTool>

    /// The offered tools that were picked, in declaration order.
    func picked(among offered: [AgentTool]) -> [AgentTool] {
        let chosen = Set(tools.elements)
        return offered.filter(chosen.contains)
    }

    static func schema(tools: [AgentTool]) -> StructuredSchema {
        .object(name: "ToolSelection", description: "Which of the tools the task needs.", properties: [
            .init("tools", .array(of: .string(choices: tools.map(\.rawValue)), maxItems: tools.count), description: "The tools the task needs, by name; empty if none of them helps."),
        ])
    }
}

/// The thinker's read-only calls for the chat's tools path (`think.calls`), limited to the lookup tools.
struct LookupCalls: Codable, Hashable, Sendable {
    @Default var calls: LossyArray<ToolCall>

    static let maxCalls = 3

    func runnable(among tools: [AgentTool]) -> [ToolCall] {
        Array(calls.elements.filter { tools.contains($0.tool) }.compactMap { $0.validated() }.prefix(Self.maxCalls))
    }

    static func schema(tools: [AgentTool]) -> StructuredSchema {
        var call: [StructuredSchema.Property] = [
            .init("tool", .string(choices: tools.map(\.rawValue)), description: "Tool to run."),
            .init("path", .string(), description: "File or folder path exactly as in the listing (. is the current folder, ~ the home folder)."),
            .init("query", .string(), description: "Search text naming what to find, or a date phrase. Empty if not needed."),
        ]
        if tools.contains(.runCommand) {
            call.append(.init("command", .array(of: .string(), maxItems: 12), description: "For run_command only: a read-only command, the program and its arguments as separate items, e.g. [\"git\", \"status\"]. Empty otherwise."))
        }
        return .object(name: "Lookup", description: "The read-only calls to make.", properties: [
            .init("calls", .array(of: .object(name: "LookupCall", properties: call), maxItems: maxCalls), description: "Up to 3 independent calls with concrete arguments."),
        ])
    }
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
