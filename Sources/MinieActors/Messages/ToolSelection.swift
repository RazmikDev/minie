import Foundation
import MinieCore

/// Worker → tools selector: which tools a task needs.
public struct ToolSelectRequest: Codable, Sendable, Hashable {
    public var query: String
    /// File-changing tools may be selected.
    @Default public var mayChange: Bool

    public init(query: String, mayChange: Bool = false) {
        self.query = query
        self.mayChange = mayChange
    }
}

extension ToolSelectRequest: ActorRequest {
    typealias Response = ToolSelection
    static var recipient: TaskKind { ActorKind.toolsSelector }
}

/// Tools selector → worker: tool names only, in declaration order; the caller writes the arguments.
public struct ToolSelection: Codable, Sendable, Hashable {
    @Default public var tools: [ActorTool]

    public init(tools: [ActorTool] = []) {
        self.tools = tools
    }
}
