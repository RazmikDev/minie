import Foundation
import MinieCore

/// The thinker's prompts: the decision in passes and the read-only calls of the tools path.
extension Prompts {
    private static let decideInstructions = """
    You are Minie's thinker. Minie runs in a folder on the user's Mac. Read the conversation and the facts, think the
    latest message through (what is needed, what is known, what is missing), and choose how Minie handles it:
    - respond: nothing on this Mac needs to be looked at or done; the conversation, general knowledge or the facts
      already answer it.
    - tools: one to three independent read-only lookups answer it. What Minie can do, which tools it has and what
      this session allows are not in the facts: list_tools looks them up.
    - worker: it needs several dependent steps, a command, a web page or a change on this Mac. A request to create,
      change, move, copy, delete or run something is always worker, never respond or tools.
    Only the results of earlier work show what Minie really found or changed; an assistant reply marked "answered
    without checking the Mac" is not evidence. When the user doubts or corrects an earlier answer, or asks for more
    than the results show, check again with tools or a worker.
    Write the goal for an agent that cannot see the conversation: self-contained, with every reference written out,
    saying what to find or do, not which tool to use.
    \(principles)
    \(untrusted)
    """

    /// One pass of the guided decision with everything the chat itself sees: its environment facts (without a chat,
    /// the session facts), the folder's top-level entries, compact results of earlier work, the whole conversation
    /// (the caller fits it to the window), the latest message and, from the second pass on, the earlier passes'
    /// thinking to check. Greedy: each pass differs from the last by what it is shown, not by sampling.
    static func decide(_ message: String, history: [ChatTurn], memory: [String], environment: [String] = [], workingDirectory: String, entries: [String], repository: String? = nil, constants: RuntimeConstants, earlier: [String] = []) -> ModelRequest {
        var prompt = environment.isEmpty ? "\(constants.summary())\n" : "Facts, read from this Mac just now:\n" + environment.map { "- \($0)\n" }.joined()
        prompt += "Current folder (.): \(workingDirectory)\n"
        if !entries.isEmpty { prompt += "It contains: \(entries.joined(separator: ", "))\n" }
        if let repository {
            prompt += "It is in a Git repository (root: \(repository)).\n"
        }
        prompt += "Read-only tools for the tools action: " + ActorTool.lookupTools.map(\.callSignature).joined(separator: ", ")
        prompt += "; run_command takes only read-only commands here.\n"
        prompt += "A worker can also run other commands, read web pages and change files, each after the user approves.\n"
        if !memory.isEmpty {
            prompt += "Results of earlier work in this conversation:\n" + fenced(memory.joined(separator: "\n")) + "\n\n"
        }
        if !history.isEmpty {
            prompt += "Conversation:\n" + transcript(history, singleLine: true, markUnchecked: true) + "\n"
        }
        prompt += "Latest message from the user: \(message.singleLine)\n"
        if !earlier.isEmpty {
            prompt += "\nYour thinking so far on this message:\n"
            prompt += earlier.enumerated().map { "Pass \($0.offset + 1): \($0.element)" }.joined(separator: "\n") + "\n"
            prompt += "Look again: check it against the conversation and the facts, correct what is wrong or missing, and decide.\n"
        }
        prompt += "\nHow should Minie handle it?"
        return ModelRequest(templateID: "think.decide", templateVersion: 13, instructions: decideInstructions, prompt: prompt, maximumResponseTokens: 500, temperature: 0)
    }

    private static let lookupInstructions = """
    You are Minie's thinker, writing the read-only calls that answer a task with the tools listed: only the calls it
    needs, at most three independent ones, with concrete arguments (paths exactly as listed, search text that names
    what to find, a command's arguments as separate list items).
    \(principles)
    \(untrusted)
    """

    static func lookup(task: String, dates: String? = nil, tools: [ActorTool], workingDirectory: String, entries: [String]) -> ModelRequest {
        var prompt = "Current folder (.): \(workingDirectory)\n"
        if !entries.isEmpty { prompt += "It contains:\n" + fenced(entries.joined(separator: ", ")) + "\n" }
        prompt += "Tools:\n" + tools.map { "- \($0.callSignature): \($0.usage)" }.joined(separator: "\n") + "\n"
        prompt += "Task: \(task.singleLine)\n"
        if let dates { prompt += dates + "\n" }
        prompt += "\nWhich calls answer it?"
        return ModelRequest(templateID: "think.calls", templateVersion: 6, instructions: lookupInstructions, prompt: prompt, maximumResponseTokens: 250, temperature: 0)
    }
}
