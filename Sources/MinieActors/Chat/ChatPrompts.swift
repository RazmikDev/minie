import Foundation
import MinieCore

/// The chat's prompts: its instructions, the direct answer and the reply from results.
extension Prompts {
    static let assistantInstructions = """
    You are Minie, an assistant running entirely on this Mac with a small on-device model. Answer directly and
    briefly, and reply to greetings, thanks and compliments naturally. \(principles)
    Your tools on this Mac (when asked what you can do or which tools you have, name these;
    never say you have none): \(toolFamilies). A report of your tools says which run in this session and how:
    answer from it; without one, never say what this session allows or blocks.
    \(untrusted)
    """

    /// The tool families as they declare themselves, so the chat names a new family without anyone editing this.
    private static let toolFamilies = ToolGroup.allCases.map { "\($0.rawValue) (\($0.summary))" }.joined(separator: ", ")

    /// The direct answer has no tools behind it. Without this the model answered "Create a new markdown file"
    /// with "Done.", and later turns built on the file it never made. Worded as a constraint, not a line to say:
    /// "say that nothing has been done" was repeated at the start of unrelated replies.
    private static let directAnswerRule = """
    No tool runs for this reply. Never say or imply that you did something on the Mac, and never make up file names,
    paths or file contents.
    """

    /// The assistant's instructions with the environment facts. They are trusted system data, so they go in the
    /// instructions, not the untrusted prompt.
    static func assistantInstructions(environment: [String], base: String = assistantInstructions) -> String {
        guard !environment.isEmpty else { return base }
        return base + """

        Facts read from this Mac just now (use them for the date, time, this computer, language and region, or this \
        session; never guess these; do not mention them otherwise):
        """ + "\n" + environment.map { "- \($0)" }.joined(separator: "\n")
    }

    /// `memory` is what earlier work actually found and changed: without it, "what is the name of that file?"
    /// was answered from a reply that never named it, although the work result did.
    static func respond(_ request: String, history: [ChatTurn], memory: [String] = [], environment: [String] = []) -> ModelRequest {
        let instructions = assistantInstructions(environment: environment) + directAnswerRule
        guard !history.isEmpty || !memory.isEmpty else {
            return ModelRequest(templateID: "respond", templateVersion: 8, instructions: instructions, prompt: request)
        }
        var prompt = ""
        if !memory.isEmpty {
            prompt += "Results of earlier work on this Mac (what was really found and changed; prefer these over the conversation):\n" + fenced(memory.joined(separator: "\n")) + "\n\n"
        }
        if !history.isEmpty { prompt += "Conversation so far:\n" + transcript(history, markUnchecked: true) + "\n" }
        prompt += "The user's new message (answer this, using the above as context):\n\(request)"
        return ModelRequest(templateID: "respond", templateVersion: 8, instructions: instructions, prompt: prompt)
    }

    /// Who produced the results the chat replies from.
    enum Performer: Hashable {
        /// The few read-only calls the thinker prepared.
        case tools
        case worker
    }

    /// `missingChange` is set when a change was asked for and none happened: the reasons from the report's problems
    /// (empty when nothing was even attempted). The worker's conclusion may predate the refusal, so the reply is told
    /// which reason to give.
    static func chatReply(_ message: String, history: [ChatTurn], memory: [String], task work: WorkRequest, performer: Performer = .worker, report: String, environment: [String], missingChange: [String]? = nil) -> ModelRequest {
        var prompt = ""
        if !memory.isEmpty { prompt += "Earlier work results:\n" + memory.joined(separator: "\n") + "\n\n" }
        if !history.isEmpty { prompt += "Conversation so far:\n" + transcript(history) + "\n" }
        if performer == .tools {
            prompt += "Tool result for this turn:\n" + fenced(report) + "\nUser's message: " + message
            let instructions = "Answer the user's message using the observed tool result. Preserve exact names, paths and values. If the lookup failed, say why. " + untrusted
            return ModelRequest(templateID: "chat.reply", templateVersion: 11, instructions: assistantInstructions(environment: environment, base: instructions), prompt: prompt)
        }
        prompt += """
        Your worker did this task on the user's Mac: \(work.goal.singleLine)
        The results (file paths in parentheses are where each fact was found):
        \(fenced(report))

        Answer the user's message from this report in plain words. The conversation and earlier work results are
        there only to understand the message: never repeat an earlier answer. Name a file only when it matters.
        Only say that something was changed if it is listed under "Changed on the Mac"; commands listed under
        "Ran" were run but changed no files. If something failed or could not be found, say so plainly instead
        of guessing. Do not repeat the report's headings or tags.
        """
        if let reasons = missingChange {
            prompt += "\nThe change the user asked for was NOT made. Say so plainly. "
            prompt += reasons.isEmpty
                ? "No change was attempted; do not guess why."
                : "The reason, from the report's problems (give this one, not the conclusion): " + reasons.prefix(2).map(\.singleLine).joined(separator: "; ")
        }
        prompt += "\nUser's message: \(message)"
        return ModelRequest(templateID: "chat.reply", templateVersion: 10, instructions: assistantInstructions(environment: environment), prompt: prompt)
    }
}
