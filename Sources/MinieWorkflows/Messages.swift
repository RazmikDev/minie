import Foundation
import MinieCore

// Typed messages between the roots (chat agent, headless respond), the thinker, the worker and extraction
// subagents. Codable on the wire (task input and output); rendered into prompts as one-line records so each costs
// a few tokens:
//   G <goal>                 W <context the worker needs>
//   F <fact> @<source>       C <change made>        R <command run>    P <problem>
//   S <status>               A <the worker's conclusion>

/// One exchange of a conversation, as an interface keeps it and the roots read it.
public struct ChatTurn: Codable, Sendable, Hashable {
    public enum Role: String, Codable, Sendable { case user, assistant }
    public var role: Role
    public var text: String

    public init(role: Role, text: String) {
        self.role = role
        self.text = text
    }
}

/// Root → thinker: the message (the session request) with whatever conversation the root keeps. Headless roots
/// send it empty.
public struct ThinkRequest: Codable, Sendable, Hashable {
    /// Recent turns, oldest first, already trimmed to the root's context budget.
    @Default public var history: [ChatTurn]
    /// Compact results of earlier work, oldest first.
    @Default public var memory: [String]
    /// Act even when the wording does not look like it needs tools (`--agent`).
    @Default public var forceAct: Bool

    public init(history: [ChatTurn] = [], memory: [String] = [], forceAct: Bool = false) {
        self.history = history
        self.memory = memory
        self.forceAct = forceAct
    }
}

/// Thinker → root: how to handle the message, and the worker's task when tools are needed.
public struct Decision: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, CaseIterable, DefaultValue {
        /// Answer from knowledge, the conversation and environment facts; nothing is looked up or changed.
        case respond
        /// A few read-only tool calls the thinker already chose (`work.calls`), then answer from their results.
        case quick
        /// Hand `work` to the worker for reasoning rounds, changes and commands; answer from its report.
        case delegate

        /// Used when a verdict omits `action`: the worker can always find out.
        public static var defaultValue: Kind { .delegate }
    }

    public var kind: Kind
    public var work: WorkRequest?
    /// Why, in a few words (for progress and diagnostics), e.g. "path named", "model: needs files".
    public var reason: String

    public init(kind: Kind, work: WorkRequest? = nil, reason: String) {
        self.kind = kind
        self.work = work
        self.reason = reason
    }

    public static func respond(_ reason: String) -> Decision { Decision(kind: .respond, reason: reason) }
    public static func quick(_ work: WorkRequest, reason: String) -> Decision { Decision(kind: .quick, work: work, reason: reason) }
    public static func delegate(_ work: WorkRequest, reason: String) -> Decision { Decision(kind: .delegate, work: work, reason: reason) }
}

/// One tool call as the model proposes it: the thinker's quick lookups carry a tool, path and query; the worker's
/// rounds add a command, destination or content where the tool needs one.
public struct ToolCall: Codable, Sendable, Hashable {
    public var tool: AgentTool
    /// File or folder path; `.` is the current folder.
    @Default public var path: String
    /// Search text, date phrase, "staged" for git_diff, "from line N" for read_file, text to find for replace_text.
    @Default public var query: String
    /// Program and arguments, for `run_command` only.
    @Default public var command: [String]
    /// Target for move/copy.
    @Default public var destination: String
    /// New file content (create_file) or replacement text (replace_text).
    @Default public var content: String

    public init(tool: AgentTool, path: String = ".", query: String = "", command: [String] = [], destination: String = "", content: String = "") {
        self.tool = tool
        self.path = path
        self.query = query
        self.command = command
        self.destination = destination
        self.content = content
    }

    /// Trimmed arguments with `.` for an empty path, or nil when the tool lacks what it needs (a command, a
    /// destination, text to find) and the call cannot run.
    func validated() -> ToolCall? {
        var call = self
        call.path = path.trimmed
        call.query = query.trimmed
        call.destination = destination.trimmed
        call.command = command.filter { !$0.isEmpty }
        switch tool {
        case .runCommand where call.command.isEmpty: return nil
        case .moveItem where call.destination.isEmpty, .copyItem where call.destination.isEmpty: return nil
        case .createFile where call.path.isEmpty, .createFolder where call.path.isEmpty, .replaceText where call.query.isEmpty: return nil
        default: break
        }
        if call.path.isEmpty { call.path = "." }
        return call
    }
}

/// Thinker or chat agent → worker: a self-contained task. The worker never sees the conversation.
public struct WorkRequest: Codable, Sendable, Hashable {
    public enum Mode: String, Codable, Sendable, DefaultValue {
        /// Grounding, then reason–act rounds.
        case deep
        /// Run `calls` once and report, no reasoning.
        case quick

        public static var defaultValue: Mode { .deep }
    }

    public var goal: String
    /// Facts from the conversation the worker needs (short lines).
    @Default public var context: [String]
    /// The user asked for changes (create, move, edit, run).
    @Default public var mayChange: Bool
    /// Routed only because the request names identifiers: report `notApplicable` if this folder does not define them.
    @Default public var requireMatches: Bool
    @Default public var mode: Mode
    /// The read-only calls of a quick lookup, chosen by the thinker.
    @Default public var calls: [ToolCall]

    public init(goal: String, context: [String] = [], mayChange: Bool = false, requireMatches: Bool = false, mode: Mode = .deep, calls: [ToolCall] = []) {
        self.goal = goal
        self.context = context
        self.mayChange = mayChange
        self.requireMatches = requireMatches
        self.mode = mode
        self.calls = calls
    }

    public var rendered: String {
        (["G \(goal)"] + context.map { "W \($0)" }).joined(separator: "\n")
    }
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

/// Worker → root: what was found, changed and what failed. Never raw tool output.
public struct WorkReport: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable {
        case done, partial, notApplicable, failed

        /// How a task whose value is this report finishes: a failed report still carries what was learned.
        var completion: CompletionStatus {
            switch self {
            case .done, .notApplicable: .completed
            case .partial, .failed: .partial
            }
        }
    }

    public var status: Status
    /// The worker's own one-sentence answer, written when it decided enough was known.
    public var conclusion: String?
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

/// Worker → extraction subagent: one large tool output and what the worker is looking for.
public struct ExtractRequest: Codable, Sendable, Hashable {
    public var goal: String
    /// Which call produced the text, e.g. `read_file(/path/Package.swift)`.
    public var label: String
    /// Default source for facts (path or tool); line numbers are appended when the extractor gives them.
    public var source: String
    public var text: String
}

/// Extraction subagent → worker.
public struct Extract: Codable, Sendable, Hashable {
    public var relevant: Bool
    public var facts: [Finding]

    public static let maxFacts = 8
}

/// The worker's result with its provenance, as the roots and the worker task see it.
struct WorkOutcome: Sendable {
    var report: WorkReport
    var warnings: [TaskWarning] = []
    var sources: [SourceReference] = []
}

/// Root → interface: what a chat turn or a headless request produced. Only `reply` is for the user; `memory` is
/// what the chat agent keeps for later turns; `report` is the worker's, for machine-readable output.
public struct Reply: Codable, Sendable, Hashable {
    public var reply: String
    public var memory: String?
    public var report: WorkReport?

    public init(_ reply: String, memory: String? = nil, report: WorkReport? = nil) {
        self.reply = reply
        self.memory = memory
        self.report = report
    }

    /// The task's structured value.
    var value: ResultValue {
        .structured((try? JSONValue.encode(self)) ?? ["reply": .string(reply)])
    }
}
