import Foundation
import MinieCore

/// `ToolsSelector` as a dispatcher task (`tools.select`): `ToolSelectRequest` → `ToolSelection`.
public struct ToolsSelectHandler: TaskHandler {
    public let kind = WorkflowKind.selectTools
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let request = try context.task.input.decode(ToolSelectRequest.self)
        let selection = await ToolsSelector(context).select(request)
        return .completed(.structured(try JSONValue.encode(selection)))
    }
}

/// Selects tools by query and returns their names only; the caller writes the arguments. The tools are grouped
/// (`ToolGroup`); the groups the query plausibly needs are picked lexically, then each is matched by its own guided
/// generation, all in parallel (the dispatcher's model slots bound how many run at once). A group sees only its own
/// tools, so no prompt has to weigh all of them.
final class ToolsSelector: LocalAgent, @unchecked Sendable {
    /// Generations kept for what follows the selection (the caller's next step and the reply).
    static let reserve = 2

    init(_ context: TaskContext) {
        super.init(context, role: "ToolsSelector")
    }

    func select(_ request: ToolSelectRequest) async -> ToolSelection {
        var groups = ToolGroup.candidates(for: request.query, mayChange: request.mayChange, readOnly: request.readOnly)
        let affordable = await context.remainingBudget().generations - Self.reserve
        guard affordable >= 1 else { return ToolSelection() }
        if groups.count > affordable { groups = Array(groups.prefix(affordable)) }

        await announce("matching \(groups.map(\.rawValue).joined(separator: ", "))")
        let picks = await withTaskGroup(of: (ToolGroup, [AgentTool]).self) { tasks in
            for group in groups {
                tasks.addTask { [self] in
                    let pick = await generate(Prompts.pick(group, query: request.query), schema: ToolPick.schema(for: group), as: ToolPick.self)
                    return (group, pick?.picked(from: group) ?? [])
                }
            }
            var picked: [ToolGroup: [AgentTool]] = [:]
            for await (group, tools) in tasks { picked[group] = tools }
            return picked
        }
        let allowed = CallVetting.allowed(mayChange: request.mayChange, readOnly: request.readOnly)
        let chosen = Set(picks.values.flatMap { $0 }).intersection(allowed)
        let tools = AgentTool.allCases.filter(chosen.contains)
        await announce(tools.isEmpty ? "no tool fits" : tools.map(\.rawValue).joined(separator: ", "))
        return ToolSelection(tools: tools)
    }
}
