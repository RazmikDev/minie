import Foundation
import MinieCore

/// A worker → `ToolsSelector`: which tools a task needs.
public struct ToolSelectRequest: Codable, Sendable, Hashable {
    public var query: String
    /// File-changing tools may be selected.
    @Default public var mayChange: Bool

    public init(query: String, mayChange: Bool = false) {
        self.query = query
        self.mayChange = mayChange
    }
}

/// `ToolsSelector` → caller: tool names only, in declaration order; the caller writes the arguments.
public struct ToolSelection: Codable, Sendable, Hashable {
    @Default public var tools: [AgentTool]

    public init(tools: [AgentTool] = []) {
        self.tools = tools
    }
}
