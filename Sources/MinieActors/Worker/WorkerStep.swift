import Foundation
import MinieCore

/// One reason–act round of the worker (`worker.step`).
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
    static func schema(tools: [ActorTool], mayChange: Bool) -> StructuredSchema {
        makeSchema(tools: tools, mayChange: mayChange && tools.contains(where: \.changesFiles))
    }

    private static func makeSchema(tools: [ActorTool], mayChange: Bool) -> StructuredSchema {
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
        return .object(name: "WorkerStep", description: "Reasoning and the next action.", properties: [
            .init("thought", .string(), description: "One short sentence: what is known so far and what to do next. When answering, state the answer itself."),
            .init("action", .string(choices: Action.allCases.map(\.rawValue)), description: "call_tools to gather more information, split to hand independent parts to fresh workers, answer when enough is known."),
            .init("calls", .array(of: .object(name: "ToolCall", properties: call), description: "Independent tool calls to run now, in parallel. Empty when answering.", maxItems: maxParallelCalls)),
            .init("subtasks", .array(of: .string(), maxItems: maxSubtasks), description: "For split only: up to 3 self-contained subtasks. Empty otherwise."),
        ])
    }
}
