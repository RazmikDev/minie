import Foundation

extension ActorTool {
    /// The tools a worker is offered for `request`: the selector's pick plus the file tools (every task may need to
    /// look around), or everything when nothing was picked. File-changing tools only with change intent. Order
    /// follows the declaration, so prompts stay stable.
    static func offered(for request: WorkRequest) -> [ActorTool] {
        let base: Set<ActorTool> = request.tools.isEmpty ? Set(workerTools) : Set(request.tools).union(ToolGroup.files.tools)
        return workerTools.filter { base.contains($0) && (request.mayChange || !$0.changesFiles) }
    }
}
