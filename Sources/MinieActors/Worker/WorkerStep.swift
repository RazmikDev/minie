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

    var emptyActionReason: String? {
        switch action {
        case .callTools where runnableCalls.isEmpty: "the model requested tools without a usable call"
        case .split where namedSubtasks.isEmpty: "the model requested a split without naming any subtasks"
        default: nil
        }
    }

    /// Non-empty subtasks, each once (case-insensitively), in order: a repeated subtask would do the same work twice.
    static func distinct(_ subtasks: [String], limit: Int) -> [String] {
        var seen = Set<String>()
        return Array(subtasks.map(\.trimmed).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.prefix(limit))
    }

    /// Only the offered tools are choices: the read-only variant omits the change tools and their fields, which
    /// saves schema tokens on every round and removes the "offered but forbidden" contradiction for the small model.
    static func schema(tools: [ActorTool], mayChange: Bool, canSplit: Bool = true) -> StructuredSchema {
        var call: [StructuredSchema.Property] = [
            .init("tool", .string(choices: tools.map(\.rawValue)), description: "Tool to run."),
            .init("path", .string(), description: "File or folder path (. is the current folder, ~ the home folder). Empty for tools without a path."),
            .init("query", .string(), description: "Search text, text to find for replace_text, date phrase, 'from line N' for read_file, or web address. Empty if not needed."),
        ]
        if tools.contains(.runCommand) {
            call.append(.init("command", .array(of: .string(), maxItems: 12), description: "For run_command: program and separate arguments, or one shell line for pipes. Empty otherwise."))
        }
        if mayChange, tools.contains(.moveItem) || tools.contains(.copyItem) {
            call.append(.init("destination", .string(), description: "New path for move or copy. Empty otherwise."))
        }
        if mayChange, tools.contains(.createFile) || tools.contains(.replaceText) || tools.contains(.appendText) {
            call.append(.init("content", .string(), description: "File text, replacement or text to append. Empty to write a new file in a separate step."))
        }
        let actions = Action.allCases.filter { $0 != .split || canSplit }
        var fields: [StructuredSchema.Property] = [
            .init("thought", .string(), description: "One short sentence: what is known so far and what to do next. When answering, state the answer itself."),
            .init("action", .string(choices: actions.map(\.rawValue)), description: "call_tools to do the work, answer when finished."),
            .init("calls", .array(of: .object(name: "ToolCall", properties: call), maxItems: maxParallelCalls), description: "Calls to run now. Empty when answering."),
        ]
        if canSplit {
            fields.append(.init("subtasks", .array(of: .string(), maxItems: maxSubtasks), description: "For split only: self-contained subtasks. Empty otherwise."))
        }
        return .object(name: "WorkerStep", description: "Reasoning and the next action.", properties: fields)
    }
}
