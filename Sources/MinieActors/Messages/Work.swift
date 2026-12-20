import Foundation
import MinieCore

// Typed messages between the actors: the chat, the thinker, the worker, the tools selector and the extractor.
// Codable on the wire (task input and output); rendered into prompts as one-line records so each costs
// a few tokens:
//   G <goal>                 W <context the worker needs>
//   F <fact> @<source>       C <change made>        R <command run>    P <problem>
//   S <status>               A <the worker's conclusion>

/// Chat (or a parent worker) → worker: a self-contained task. The worker never sees the conversation.
struct WorkRequest: Codable, Sendable, Hashable {
    var goal: String
    /// Facts from the conversation the worker needs (short lines).
    @Default var context: [String]
    /// The user asked for changes (create, move, edit, run).
    @Default var mayChange: Bool
    /// Tools already selected for this task (a parent worker passes its own); empty means the worker asks the
    /// tools selector. The file tools are always offered on top.
    @Default var tools: [ActorTool]
    /// Part of a parent worker's split. A subtask is done directly: it never splits again, so the work cannot
    /// multiply (a sub-worker splitting into three more re-read the same files many times).
    @Default var isSubtask: Bool

    init(goal: String, context: [String] = [], mayChange: Bool = false, tools: [ActorTool] = [], isSubtask: Bool = false) {
        self.goal = goal
        self.context = context
        self.mayChange = mayChange
        self.tools = tools
        self.isSubtask = isSubtask
    }

    var rendered: String {
        (["G \(goal)"] + context.map { "W \($0)" }).joined(separator: "\n")
    }
}

extension WorkRequest: ActorRequest {
    typealias Response = WorkReport
    static var recipient: TaskKind { ActorKind.worker }
}

/// One fact with where it came from.
public struct Finding: Codable, Sendable, Hashable {
    public var text: String
    public var source: String?

    public init(_ text: String, source: String? = nil) {
        self.text = text
        self.source = source
    }

    public var rendered: String {
        "F \(text.singleLine)" + (source.map { " @\($0)" } ?? "")
    }
}

/// Worker → chat (or its parent worker): what was found, changed and what failed. Never raw tool output.
public struct WorkReport: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable {
        case done, partial, failed

        /// How a task whose value is this report finishes: a failed report still carries what was learned.
        var completion: CompletionStatus {
            switch self {
            case .done: .completed
            case .partial, .failed: .partial
            }
        }
    }

    public var status: Status
    /// The worker's own one-sentence answer, written when it decided enough was known.
    public var conclusion: String?
    /// The observed directory text when the user asked only for the current folder's entries.
    public var directoryListing: String?
    /// Exact result of a fully specified file operation, including refusals and requests for clarification.
    public var fileResult: String?
    @Default public var findings: [Finding]
    @Default public var changes: [String]
    /// Commands that were run (with their exit status). Running a command is not a file change.
    @Default public var commands: [String]
    @Default public var problems: [String]

    public init(status: Status, conclusion: String? = nil, findings: [Finding] = [], changes: [String] = [], commands: [String] = [], problems: [String] = []) {
        self.status = status
        self.conclusion = conclusion
        self.findings = findings
        self.changes = changes
        self.commands = commands
        self.problems = problems
    }
}
