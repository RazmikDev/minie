import Foundation
import MinieCore

/// The tools selector as a dispatcher task (`tools.select`): `ToolSelectRequest` → `ToolSelection`.
public struct ToolsSelectHandler: TaskHandler {
    public let kind = ActorKind.toolsSelector
    public let retrySafety = RetrySafety.idempotent

    public init() {}

    public func run(_ context: TaskContext) async throws -> TaskResult {
        let request = try context.task.input.decode(ToolSelectRequest.self)
        let selection = await ToolsSelectorActor(context).select(request)
        return .completed(.structured(try JSONValue.encode(selection)))
    }
}

/// Selects tools for a task and returns their names only; the worker writes the arguments. One guided generation
/// sees every tool the task may use, listed in groups with what each group is for, and names the ones that help
/// (ADR-0011). The worker is offered those plus the file tools.
final class ToolsSelectorActor: LocalActor, @unchecked Sendable {
    /// Generations kept for what follows the selection (the worker's first step and the reply).
    static let reserve = 2

    init(_ context: TaskContext) {
        super.init(context, role: "ToolsSelector")
    }

    func select(_ request: ToolSelectRequest) async -> ToolSelection {
        guard await affords(generations: 1, reserve: Self.reserve) else { return ToolSelection() }
        let allowed = CallVetting.allowed(mayChange: request.mayChange, readOnly: false)
        let offered = ActorTool.workerTools.filter(allowed.contains)
        let pick = await generate(Prompts.select(tools: offered, task: request.query), schema: ToolSelectionOutput.schema(tools: offered), as: ToolSelectionOutput.self)
        let tools = pick?.picked(among: offered) ?? []
        await announce(tools.isEmpty ? "no tool fits" : tools.map(\.rawValue).joined(separator: ", "))
        return ToolSelection(tools: tools)
    }
}
