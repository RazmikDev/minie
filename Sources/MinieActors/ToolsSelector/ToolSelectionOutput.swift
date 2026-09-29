import Foundation
import MinieCore

/// The `ToolsSelector`'s pick for a task (`tools.select`): names only, out of the tools offered.
struct ToolSelectionOutput: Codable, Hashable, Sendable {
    @Default var tools: LossyArray<AgentTool>

    /// The offered tools that were picked, in declaration order.
    func picked(among offered: [AgentTool]) -> [AgentTool] {
        let chosen = Set(tools.elements)
        return offered.filter(chosen.contains)
    }

    static func schema(tools: [AgentTool]) -> StructuredSchema {
        .object(name: "ToolSelection", description: "Which of the tools the task needs.", properties: [
            .init("tools", .array(of: .string(choices: tools.map(\.rawValue)), maxItems: tools.count), description: "The tools the task needs, by name; empty if none of them helps."),
        ])
    }
}
