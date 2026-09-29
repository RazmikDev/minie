import Foundation
import MinieCore

/// The tools selector's one pick.
extension Prompts {
    private static let selectInstructions = """
    You are Minie's tool selector. Name only the tools the task needs, by name, and nothing else.
    """

    /// The tools selector's one pick: tool names only, no arguments, out of every tool the task may use.
    static func select(tools: [ActorTool], task: String) -> ModelRequest {
        var prompt = "Tools:\n"
        for group in ToolGroup.allCases {
            let offered = group.tools.filter(tools.contains)
            guard !offered.isEmpty else { continue }
            prompt += "\(group.rawValue) (\(group.purpose)):\n"
            for tool in offered {
                prompt += "- \(tool.rawValue): \(tool.usage)\n"
            }
        }
        prompt += "Task: \(task.singleLine)\n\nWhich of these tools does the task need?"
        return ModelRequest(templateID: "tools.select", templateVersion: 3, instructions: selectInstructions, prompt: prompt, maximumResponseTokens: 120, temperature: 0)
    }
}
