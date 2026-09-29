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
    /// An assistant turn answered from a worker report (something on this Mac was actually looked at or changed).
    /// False for direct answers: those are the model's words only and never evidence that anything exists or was
    /// done, so the thinker is shown which is which.
    @Default public var checked: Bool
    /// For an assistant turn answered from tools or a worker: the compact results it was written from (a labeled
    /// `WorkReport` rendering, never raw output). It travels with its turn, so the chat is one list that yields
    /// oldest first.
    public var found: String?

    public init(role: Role, text: String, checked: Bool = false, found: String? = nil) {
        self.role = role
        self.text = text
        self.checked = checked
        self.found = found
    }

    /// What the turn costs in a prompt, results included.
    var tokens: Int { TokenEstimate.tokens(text) + (found.map(TokenEstimate.tokens) ?? 0) + 4 }
}

/// Root → thinker: the message (the session request) with what the root knows: the conversation it keeps and the
/// environment facts its reply sees. Headless roots send the conversation empty.
public struct ThinkRequest: Codable, Sendable, Hashable {
    /// The root's whole chat, oldest first. The thinker reads as much of it as fits, newest turns first: a
    /// correction ("but Tuesday is today") means something only against what came before.
    @Default public var history: [ChatTurn]
    /// Trusted facts about now, this Mac and this session, as the reply sees them (today's date, the dates the
    /// message names). Without them the thinker passed "yesterday" on unresolved, and a worker took today's commit
    /// for yesterday's.
    @Default public var environment: [String]
    /// Act even when the wording does not look like it needs tools (`--agent`).
    @Default public var forceAct: Bool

    public init(history: [ChatTurn] = [], environment: [String] = [], forceAct: Bool = false) {
        self.history = history
        self.environment = environment
        self.forceAct = forceAct
    }
}

/// Thinker → chat: which of the three actions the chat takes for the message.
public struct Decision: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, CaseIterable, DefaultValue {
        /// The chat answers from the conversation, knowledge and environment facts; nothing is looked up or changed.
        case respond
        /// The chat runs a few read-only tool calls the thinker prepared (`calls`), then answers from their results.
        case tools
        /// The chat hands `work` to a worker, waits for its report and answers from it.
        case worker

        /// Used when a verdict omits `action`: a worker can always find out.
        public static var defaultValue: Kind { .worker }
    }

    public var kind: Kind
    /// What the tools path looks up (the self-contained task the calls serve).
    @Default public var goal: String
    /// For `tools`: vetted read-only calls, at most three.
    @Default public var calls: [ToolCall]
    /// For `worker`: the task.
    public var work: WorkRequest?
    /// Why, in a few words (for progress and diagnostics), e.g. "change request", "model: answer directly".
    public var reason: String
    /// How much of the window the chat took in the thinker's decision prompt.
    public var contextUse: ContextUse?

    public init(kind: Kind, goal: String = "", calls: [ToolCall] = [], work: WorkRequest? = nil, reason: String, contextUse: ContextUse? = nil) {
        self.kind = kind
        self.goal = goal
        self.calls = calls
        self.work = work
        self.reason = reason
        self.contextUse = contextUse
    }

    public static func respond(_ reason: String) -> Decision { Decision(kind: .respond, reason: reason) }
    public static func tools(_ calls: [ToolCall], goal: String, reason: String) -> Decision { Decision(kind: .tools, goal: goal, calls: calls, reason: reason) }
    public static func worker(_ work: WorkRequest, reason: String) -> Decision { Decision(kind: .worker, goal: work.goal, work: work, reason: reason) }
}

/// One tool call as the model proposes it: the thinker's lookups for the chat carry a tool, path, query and (read-only)
/// command; the worker's rounds add a destination or content where the tool needs one.
public struct ToolCall: Codable, Sendable, Hashable {
    public var tool: AgentTool
    /// File or folder path; `.` is the current folder.
    @Default public var path: String
    /// Search text, date phrase, "from line N" for read_file, text to find for replace_text, the web address for
    /// fetch_url and open_page.
    @Default public var query: String
    /// Program and arguments, or one shell command line, for `run_command` only.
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
        case .fetchURL where call.query.isEmpty, .openPage where call.query.isEmpty: return nil
        case .moveItem where call.destination.isEmpty, .copyItem where call.destination.isEmpty: return nil
        case .createFile where call.path.isEmpty, .createFolder where call.path.isEmpty, .replaceText where call.query.isEmpty: return nil
        case .appendText where call.path.isEmpty || call.content.isEmpty: return nil
        default: break
        }
        if call.path.isEmpty { call.path = "." }
        return call
    }
}

/// Chat (or a parent worker) → worker: a self-contained task. The worker never sees the conversation.
public struct WorkRequest: Codable, Sendable, Hashable {
    public var goal: String
    /// Facts from the conversation the worker needs (short lines).
    @Default public var context: [String]
    /// The user asked for changes (create, move, edit, run).
    @Default public var mayChange: Bool
    /// Tools already selected for this task (a parent worker passes its own); empty means the worker asks the
    /// `ToolsSelector`. The file tools are always offered on top.
    @Default public var tools: [AgentTool]
    /// Part of a parent worker's split. A subtask is done directly: it never splits again, so the work cannot
    /// multiply (a sub-worker splitting into three more re-read the same files many times).
    @Default public var isSubtask: Bool

    public init(goal: String, context: [String] = [], mayChange: Bool = false, tools: [AgentTool] = [], isSubtask: Bool = false) {
        self.goal = goal
        self.context = context
        self.mayChange = mayChange
        self.tools = tools
        self.isSubtask = isSubtask
    }

    public var rendered: String {
        (["G \(goal)"] + context.map { "W \($0)" }).joined(separator: "\n")
    }
}

/// A worker → `ToolsSelector`: which tools a task needs.
public struct ToolSelectRequest: Codable, Sendable, Hashable {
    public var query: String
    /// File-changing tools may be selected.
    @Default public var mayChange: Bool

    public init(query: String, mayChange: Bool = false) {
        self.query = query
        self.mayChange = mayChange
    }
}

/// `ToolsSelector` → caller: tool names only, in declaration order; the caller writes the arguments.
public struct ToolSelection: Codable, Sendable, Hashable {
    @Default public var tools: [AgentTool]

    public init(tools: [AgentTool] = []) {
        self.tools = tools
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
/// the compact results the reply's turn keeps for later turns; `report` is the worker's, for machine-readable
/// output; `contextUse` is how much of the model's window the chat took this turn.
public struct Reply: Codable, Sendable, Hashable {
    public var reply: String
    public var memory: String?
    public var report: WorkReport?
    public var contextUse: ContextUse?

    public init(_ reply: String, memory: String? = nil, report: WorkReport? = nil, contextUse: ContextUse? = nil) {
        self.reply = reply
        self.memory = memory
        self.report = report
        self.contextUse = contextUse
    }

    /// The task's structured value.
    var value: ResultValue {
        .structured((try? JSONValue.encode(self)) ?? ["reply": .string(reply)])
    }
}

/// The chat's context: the thinker's decision prompt (instructions, facts, the chat as far as it fits, the message)
/// against the model's window. It is the one prompt that reads the whole chat; once the chat outgrows it, it stays
/// full and each new turn pushes the oldest out.
public struct ContextUse: Codable, Sendable, Hashable {
    public var tokens: Int
    public var window: Int
    /// True when `tokens` is Minie's own estimate, the one the chat is fitted with.
    public var estimated: Bool
    /// Older turns were left out to fit.
    public var isFull: Bool

    public init(tokens: Int, window: Int, estimated: Bool = false, isFull: Bool = false) {
        self.tokens = tokens
        self.window = window
        self.estimated = estimated
        self.isFull = isFull
    }

    /// The estimate for `request`, the prompt the chat was fitted into.
    init(_ request: ModelRequest, window: Int, isFull: Bool) {
        self.init(tokens: request.tokens, window: window, estimated: true, isFull: isFull)
    }

    /// Share of the window in use, 0…1.
    public var fraction: Double { window > 0 ? Double(tokens) / Double(window) : 0 }
}
