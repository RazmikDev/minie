import Foundation
import MinieCore

/// The tools selector (`ToolSelectRequest` → `ToolSelection`): selects tools for a task and returns their names
/// only; the worker writes the arguments. One guided generation (`tools.select`) sees every tool the task may use,
/// listed in groups with what each group is for, and names the ones that help (ADR-0011). The worker is offered
/// those plus the file tools.
final class ToolsSelectorActor: LocalActor, TaskActor, @unchecked Sendable {
    static let name = "ToolsSelector"
    /// Generations kept for what follows the selection (the worker's first step and the reply).
    static let reserve = 2

    private let request: ToolSelectRequest

    init(_ context: TaskContext, request: ToolSelectRequest) {
        self.request = request
        super.init(context, role: Self.name)
    }

    func run() async throws -> ActorOutcome<ToolSelection> {
        ActorOutcome(value: await select())
    }

    private func select() async -> ToolSelection {
        guard await affords(generations: 1, reserve: Self.reserve) else { return ToolSelection() }
        let allowed = CallVetting.allowed(mayChange: request.mayChange, readOnly: false)
        let offered = ActorTool.workerTools.filter(allowed.contains)
        let pick = try? await generate(Prompts.select(tools: offered, task: request.query), schema: ToolSelectionOutput.schema(tools: offered), as: ToolSelectionOutput.self)
        let tools = pick?.picked(among: offered) ?? []
        await announce(tools.isEmpty ? "no tool fits" : tools.map(\.rawValue).joined(separator: ", "))
        return ToolSelection(tools: tools)
    }
}
