import Foundation
import MinieCore
import MinieTools

/// The thinker as a dispatcher task: `ThinkRequest` → `Decision`.
public struct ThinkHandler: TaskHandler {
    public let kind = WorkflowKind.think
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let input = (try? context.task.input.decode(ThinkRequest.self)) ?? ThinkRequest()
        let decision = await ThinkerAgent(context).decide(input)
        return .completed(.structured(try JSONValue.encode(decision)))
    }
}

/// The thinker (spec §12: intent classifier + planner). It handles each new user message with the chat's history
/// and memory and returns one of three actions to the chat: respond, tools (a few read-only calls it prepared), or
/// worker (a self-contained task). It never runs a tool or answers the user itself; the chat does.
///
/// Deterministic rules settle the cheap cases without a generation (greetings, session questions,
/// acknowledgements); everything that may concern this Mac costs one guided decision (`think.decide`). For
/// `tools` it asks the `ToolsSelector` for names, reviews them one by one when there are several (`think.review`),
/// writes the calls (`think.calls`) and vets them; if none survive, the task goes to a worker.
final class ThinkerAgent: LocalAgent, @unchecked Sendable {
    /// Reviews happen only when more tools than this were selected.
    static let reviewAbove = 2

    init(_ context: TaskContext) {
        super.init(context, role: "Thinker")
    }

    func decide(_ request: ThinkRequest) async -> Decision {
        let message = context.request.text
        let mayChange = RoutingRules.asksForChange(message)
        if request.forceAct {
            await announce("acting as asked (--agent)")
            return .worker(WorkRequest(goal: message, mayChange: mayChange), reason: "forced")
        }
        // Questions about Minie's own session are answered from the constants, without tools.
        if RoutingRules.asksAboutSession(message) { return .respond("session question") }
        // A web address is something to read, and only a worker reads the web.
        if RoutingRules.namesWebAddress(message) {
            await announce("names a web address, handing it to a worker")
            return .worker(WorkRequest(goal: message, mayChange: mayChange), reason: "names a web address")
        }

        let signal = RoutingRules.signal(in: message)
        let namesIdentifiers = SearchTerms.extract(message).contains { $0.isFileName || $0.text.contains(where: \.isUppercase) }
        // Work happened in this conversation, or a recent message was about files: a follow-up may continue it
        // ("not the count, but the size"), so the model decides even without file wording.
        let workedBefore = !request.memory.isEmpty || request.history.suffix(Prompts.recentTurns).contains { $0.role == .user && RoutingRules.signal(in: $0.text) != .none }

        // Nothing points at this Mac: no file wording, no identifiers, nothing to follow up on.
        if signal == .none, !namesIdentifiers, !workedBefore { return .respond("no file wording") }
        if signal == .none, !namesIdentifiers, RoutingRules.isAcknowledgement(message) { return .respond("acknowledgement") }
        // Bare identifiers ("What is SwiftUI?") in a fresh conversation: the worker checks deterministically
        // whether this folder defines them before anything else is spent.
        if signal == .none, !workedBefore {
            return .worker(WorkRequest(goal: message, mayChange: mayChange, requireMatches: true), reason: "names an identifier; the worker checks whether this folder defines it")
        }

        // The model decides when the budget can pay for its decision plus a worker round and the reply.
        if await affords(generations: 1, reserve: 3), let decision = await consult(request, message: message, mayChange: mayChange, signal: signal) {
            return decision
        }
        // Tight budget (Instant) or no usable decision: the deterministic rules alone.
        switch signal {
        case .strong, .weak:
            await announce("file wording, handing it to a worker")
            return .worker(WorkRequest(goal: message, mayChange: mayChange), reason: "file wording")
        case .none:
            return .respond("follow-up without file wording")
        }
    }

    // MARK: The model's decision

    /// One guided generation. Its `goal` is the self-contained task, written from the conversation. A change request
    /// always goes to a worker, whose approvals and ordering handle it: neither a direct answer nor a read-only
    /// lookup can make a change, and a direct answer to one invites the model to claim it was done.
    private func consult(_ request: ThinkRequest, message: String, mayChange: Bool, signal: RoutingRules.Signal) async -> Decision? {
        // What "here" contains (one deterministic read inside the workspace), so "which class handles retries?"
        // inside a Swift package is recognized as a question about this code.
        let entries = await folderEntries()
        let prompt = Prompts.decide(message, history: request.history, memory: request.memory, workingDirectory: context.workingDirectory, entries: entries, constants: context.constants)
        guard let verdict = await generate(prompt, schema: ThinkerVerdict.schema, as: ThinkerVerdict.self) else { return nil }

        await thought(verdict.thoughtText)
        let goal = verdict.goal.trimmed.isEmpty ? message : verdict.goal.trimmed
        // The user's own words travel along, so a lossy rewrite cannot drop the actual question.
        let workContext = goal == message ? [] : ["The user wrote: \(message.singleLine)"]
        // A change request: a change verb in wording about files ("create a new markdown file"), or the model's own
        // reading of the message in context ("add a hello world message there"). A change verb alone is not one:
        // "write a haiku" stays a direct answer.
        // The model's reading counts only with a change verb in the message: it read "sum up the changes" as a
        // request to change files, and the reply then said only that nothing was changed.
        let modelSeesChange = verdict.changesMac && RoutingRules.mentionsChangeVerb(message)
        let wantsChange = (mayChange && signal != .none) || modelSeesChange
        let changeIntent = mayChange || modelSeesChange
        let action: Decision.Kind = wantsChange ? .worker : verdict.action

        switch action {
        case .respond:
            await announce("answering from the conversation")
            return .respond("model: answer directly")
        case .tools:
            if let calls = await prepareLookup(goal: goal, entries: entries), !calls.isEmpty {
                await announce("a few tools answer this: \(calls.map(\.signature).joined(separator: ", "))")
                return .tools(calls, goal: goal, reason: "model: tools")
            }
            await announce("no lookup fits, handing it to a worker")
            return .worker(WorkRequest(goal: goal, context: workContext), reason: "no lookup fits")
        case .worker:
            let overridden = wantsChange && verdict.action != .worker
            await announce(overridden ? "a change was asked for, handing it to a worker" : "handing it to a worker")
            return .worker(WorkRequest(goal: goal, context: workContext, mayChange: changeIntent), reason: overridden ? "change request" : "model: worker")
        }
    }

    // MARK: The tools path

    /// Tool names from the `ToolsSelector`, reviewed one by one when there are many, then the calls with their
    /// arguments, vetted. Nil when the budget cannot pay for it; empty when nothing usable came out.
    private func prepareLookup(goal: String, entries: [String]) async -> [ToolCall]? {
        guard await affords(generations: 2, reserve: 2) else { return nil }
        let selected = try? await delegate(WorkflowKind.selectTools, key: "select", title: "Select tools",
                                           input: ToolSelectRequest(query: goal, readOnly: true), as: ToolSelection.self)
        var tools = selected?.output?.tools ?? []
        if tools.count > Self.reviewAbove { tools = await review(tools, task: goal, message: context.request.text) }
        guard !tools.isEmpty, await affords(generations: 1, reserve: 1) else { return [] }

        let prompt = Prompts.lookup(task: goal, tools: tools, workingDirectory: context.workingDirectory, entries: entries)
        guard let lookup = await generate(prompt, schema: LookupCalls.schema(tools: tools), as: LookupCalls.self) else { return [] }
        let vetting = CallVetting(workingDirectory: context.workingDirectory, allowed: CallVetting.allowed(mayChange: false, readOnly: true),
                                  roots: context.policy.workspaceRoots, request: context.request.text + "\n" + goal)
        var calls: [ToolCall] = []
        var seen = Set<String>()
        for call in lookup.runnable(among: tools) {
            switch vetting.vet(call) {
            case .success(let call):
                if seen.insert(call.dedupeKey).inserted { calls.append(call) }
            case .failure(let rejection):
                await context.progress(rejection.message, kind: .note)
            }
        }
        return calls
    }

    /// The thinker approves or rejects each selected tool in turn, seeing what it already approved. When the budget
    /// cannot pay for another review, the rest are dropped (never approved unseen); if nothing was approved yet, the
    /// first tool stands.
    ///
    /// Tools of a group the user's own words point at are kept without review: the review rejected git_status for
    /// "sum up the changes in the repo", and the answer then said nothing had changed.
    private func review(_ tools: [AgentTool], task: String, message: String) async -> [AgentTool] {
        let named = ToolGroup.namedGroups(in: message)
        var approved: [AgentTool] = []
        for (index, tool) in tools.enumerated() {
            if named.contains(ToolGroup.of(tool)) {
                approved.append(tool)
                await announce("keeps \(tool.rawValue): the request is about \(ToolGroup.of(tool).rawValue)")
                continue
            }
            guard await affords(generations: 1, reserve: 2) else {
                var rest = Array(tools[index...])
                if approved.isEmpty { approved.append(rest.removeFirst()) }
                if !rest.isEmpty {
                    await context.warn(TaskWarning("reviewSkipped", "\(rest.count) selected tool(s) were dropped unreviewed because the budget ran short."))
                }
                break
            }
            let verdict = await generate(Prompts.toolReview(task: task, tool: tool, approved: approved), schema: ReviewVerdict.schema, as: ReviewVerdict.self)
            let reason = verdict?.reason.trimmed ?? ""
            if verdict?.approve == true {
                approved.append(tool)
                await announce("approves \(tool.rawValue)" + (reason.isEmpty ? "" : ": \(reason)"))
            } else {
                await announce("rejects \(tool.rawValue): " + (verdict == nil ? "the review could not be read" : reason.isEmpty ? "not needed" : reason))
            }
        }
        return approved
    }

    /// The current folder's top-level entries (one deterministic read inside the workspace, never a prompt).
    private func folderEntries() async -> [String] {
        let listing = try? await context.invoke(ListDirectoryTool(), .init(path: context.workingDirectory, limit: 30))
        return listing?.value.entries.map(\.displayName) ?? []
    }
}
