import Foundation
import MinieCore

/// Worker → tools selector: which tools a task needs.
struct ToolSelectRequest: Codable, Sendable, Hashable {
    var query: String
    /// File-changing tools may be selected.
    @Default var mayChange: Bool

    init(query: String, mayChange: Bool = false) {
        self.query = query
        self.mayChange = mayChange
    }
}

extension ToolSelectRequest: ActorRequest {
    typealias Response = ToolSelection
    static var recipient: TaskKind { ActorKind.toolsSelector }
}

/// Tools selector → worker: tool names only, in declaration order; the caller writes the arguments.
struct ToolSelection: Codable, Sendable, Hashable {
    @Default var tools: [ActorTool]

    init(tools: [ActorTool] = []) {
        self.tools = tools
    }
}
