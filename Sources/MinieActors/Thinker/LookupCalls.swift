import Foundation
import MinieCore

/// The thinker's read-only calls for the chat's tools path (`think.calls`), limited to the lookup tools.
struct LookupCalls: Codable, Hashable, Sendable {
    @Default var calls: LossyArray<ToolCall>

    static let maxCalls = 3

    func runnable(among tools: [ActorTool]) -> [ToolCall] {
        Array(calls.elements.filter { tools.contains($0.tool) }.compactMap { $0.validated() }.prefix(Self.maxCalls))
    }

    static func schema(tools: [ActorTool]) -> StructuredSchema {
        var call: [StructuredSchema.Property] = [
            .init("tool", .string(choices: tools.map(\.rawValue)), description: "Tool to run."),
            .init("path", .string(), description: "File or folder path exactly as in the listing (. is the current folder, ~ the home folder)."),
            .init("query", .string(), description: "Search text naming what to find, or a date phrase. Empty if not needed."),
        ]
        if tools.contains(.runCommand) {
            call.append(.init("command", .array(of: .string(), maxItems: 12), description: "For run_command only: a read-only command, the program and its arguments as separate items, e.g. [\"git\", \"status\"]. Empty otherwise."))
        }
        return .object(name: "Lookup", description: "The read-only calls to make.", properties: [
            .init("calls", .array(of: .object(name: "LookupCall", properties: call), maxItems: maxCalls), description: "Up to 3 independent calls with concrete arguments."),
        ])
    }
}
