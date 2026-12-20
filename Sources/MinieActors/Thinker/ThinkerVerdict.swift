import Foundation
import MinieCore

struct FileIntent: Codable, Sendable {
    enum Action: String, Codable, CaseIterable { case lookup, change, other }
    let action: Action
    static let schema = StructuredSchema.object(name: "FileIntent", properties: [
        .init("action", .string(choices: Action.allCases.map(\.rawValue)), description: "What the user requests.")
    ])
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

    /// A scalar or a stray token in the goal field cannot describe a task for another actor.
    /// Keep the historic empty-goal fallback and single-word goals grounded in the conversation.
    func hasUsableGoal(message: String, history: [ChatTurn]) -> Bool {
        let goal = goal.trimmed.lowercased()
        // Constrained generation can fill every prose field with booleans and copy
        // the routing choices into the goal. Neither provides a task to act on.
        let prose = [needs, known, missing].map { $0.trimmed.lowercased() }.filter { !$0.isEmpty }
        if !prose.isEmpty && prose.allSatisfy(Self.isScalar) { return false }
        if prose.count >= 2 && prose.allSatisfy({ $0 == goal }) { return false }
        if goal.isEmpty { return true }
        // A worker cannot see the conversation. These stock instructions give it no task or subject.
        if effectiveAction != .respond,
           ["respond to the user's message", "answer the user's message", "answer the user's question"].contains(goal.trimmingCharacters(in: .punctuationCharacters)) { return false }
        let words = goal.split { !$0.isLetter && !$0.isNumber }
        if Self.isScalar(goal) || (!words.isEmpty && words.allSatisfy { Decision.Kind(rawValue: String($0)) != nil }) { return false }
        if effectiveAction == .respond || goal.contains(where: \.isWhitespace) { return true }
        return ([message] + history.map(\.text)).contains { text in
            text.lowercased().split(whereSeparator: \.isWhitespace).contains(Substring(goal))
        }
    }

    private static func isScalar(_ value: String) -> Bool {
        ["true", "false", "null"].contains(value) || Double(value) != nil
    }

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
        .init("needs", .string(), description: "One sentence: what the user needs now, with every reference resolved."),
        .init("known", .string(), description: "One sentence: what earlier results already establish about it, or \"nothing\"; replies that never checked the Mac do not count."),
        .init("missing", .string(), description: "One sentence: what must still be looked at or done on this Mac to answer, Minie's own tools and what this session allows included, or \"nothing\" when the answer is complete without touching the Mac."),
        .init("changes_mac", .boolean(), description: "True only if the user asks Minie to make a change: create, edit, move, copy, delete or run something. Questions about changes that already happened (Git changes, what changed) are false."),
        .init("action", .string(choices: Decision.Kind.allCases.map(\.rawValue)), description: "respond, tools or worker, as the instructions define them."),
        .init("goal", .string(), description: "The self-contained task for an agent that cannot see the conversation: what to find out or do now, exactly as the user asked it, with every reference written out. Write it for every action."),
        .init("think_more", .boolean(), description: "True only if another look could change the action: the message is ambiguous, refers to something not pinned down, or the earlier thinking missed something. False when it is clear."),
    ])
}
