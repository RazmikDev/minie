import Foundation
import MinieCore

/// The worker's prompts: each reason–act step, a new file's content, and the plan when memory runs short.
extension Prompts {
    private static let workerStepInstructions = """
    You are Minie's worker. Each step, write one short thought, then call tools or answer. Call independent tools
    together. Answer when you know enough or nothing more can be found; the thought then states the answer itself,
    with the exact names and values found. Use paths exactly as listings show them, relative to the current folder,
    and search when unsure where something is. Give a command's arguments as separate list items. Never repeat a
    call; calls that cannot work are rejected before they run, with the reason.
    When the task asks for a change, make it with the tools that change files. \(approvals) Calls in a round that
    changes something run in the order listed; create_file never overwrites, append_text adds to a file, and
    run_command never deletes or overwrites files.
    \(principles)
    \(untrusted)
    """

    static func workerStep(_ request: WorkRequest, workingDirectory: String, scratchpad: [Entry], canSplit: Bool, constants: RuntimeConstants, retryFeedback: String? = nil) -> ModelRequest {
        var prompt = "\(constants.summary())\n"
        prompt += """
        Current folder (.): \(workingDirectory)
        Home folder (~): \(constants.homeDirectory)
        Standard folders: ~/Downloads, ~/Desktop, ~/Documents, ~/Pictures
        Tools:

        """
        for tool in ActorTool.offered(for: request) {
            prompt += "- \(tool.callSignature): \(tool.usage)\n"
        }
        if canSplit {
            prompt += "If the task has two or three independent parts, each a piece of work of its own, choose split and list them as self-contained subtasks; never split one lookup or work on a single file.\n\n"
        }
        prompt += "Task:\n\(request.rendered)\n"
        if !request.mayChange {
            prompt += "The user did not ask for changes: do not create, move, copy, edit or run anything that changes files.\n"
        }
        if scratchpad.isEmpty {
            prompt += "\nNothing gathered yet."
        } else {
            prompt += "\nGathered so far (F = fact, @ = source):\n"
            for (index, entry) in scratchpad.enumerated() {
                prompt += "\(index + 1). \(entry.label)\n\(fenced(entry.data))\n"
            }
        }
        if let retryFeedback {
            prompt += "\nThe previous step did no work because \(retryFeedback). For call_tools, include at least one listed tool in calls with its required arguments. If the observations already answer the task, choose answer and put the result in thought.\n"
        }
        prompt += "\nWhat is your thought, and what is the next action?"
        return ModelRequest(templateID: "worker.step", templateVersion: 12, instructions: workerStepInstructions, prompt: prompt, maximumResponseTokens: 800, temperature: 0)
    }

    private static let fileContentInstructions = """
    You write the complete text of a new file exactly as it will be saved: only its content, with no explanation,
    code fences or title line that is not part of the file. Use only names, paths and values from the task and the
    facts. \(untrusted)
    """

    /// The text of a file the worker decided to create, written in its own generation with a full output budget.
    static func fileContent(_ request: WorkRequest, path: String, known: [String]) -> ModelRequest {
        var prompt = "Task:\n\(request.rendered)\n\n"
        if !known.isEmpty { prompt += "Facts found on this Mac:\n" + fenced(known.map { "- \($0)" }.joined(separator: "\n")) + "\n\n" }
        if let kind = fileKind(path) { prompt += "The file is \(kind); write content of that kind.\n" }
        prompt += "Write the full content of the new file \(path):"
        return ModelRequest(templateID: "worker.content", templateVersion: 3, instructions: fileContentInstructions, prompt: prompt, maximumResponseTokens: 1_500, temperature: 0)
    }

    /// What kind of text a file name calls for, so a ".md" file is not written as a shell script.
    private static func fileKind(_ path: String) -> String? {
        switch (path as NSString).pathExtension.lowercased() {
        case "md", "markdown": "a Markdown document"
        case "txt": "a plain text file"
        case "swift": "Swift source code"
        case "py": "Python source code"
        case "js": "JavaScript source code"
        case "ts": "TypeScript source code"
        case "json": "a JSON document"
        case "yml", "yaml": "a YAML document"
        case "toml": "a TOML document"
        case "sh", "zsh", "bash": "a shell script"
        case "html": "an HTML document"
        case "css": "a CSS stylesheet"
        case "csv": "a CSV table"
        default: nil
        }
    }

    private static let planInstructions = """
    You are the planning step of Minie's worker; its working memory is nearly full. Split what is still unresolved
    into at most 3 independent subtasks. Each goes to a fresh worker that sees only its text, so include every name
    and path it needs; skip work already done.
    """

    static func plan(_ request: WorkRequest, known: [String]) -> ModelRequest {
        var prompt = "Task:\n\(request.rendered)\n\nAlready known:\n"
        prompt += known.isEmpty ? "(nothing yet)\n" : known.joined(separator: "\n") + "\n"
        prompt += "\nList the remaining subtasks (empty if nothing remains)."
        return ModelRequest(templateID: "worker.plan", templateVersion: 2, instructions: planInstructions, prompt: prompt, maximumResponseTokens: 300, temperature: 0)
    }
}
