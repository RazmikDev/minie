import Foundation
import MinieCore

/// The only information about the available tools passed to a strategy.
struct Provider: Decodable, Sendable {
    let id: String
    let description: String
    let operations: [Operation]
}

struct Operation: Decodable, Sendable {
    struct Slot: Decodable, Sendable {
        let name: String
        let values: [String]?
        let needs: String?
    }
    struct Check: Decodable, Sendable {
        let read: String
        let equals: String
    }

    let id: String
    let goal: String
    let inputs: [Slot]
    let produces: String? // Internal typed result, usable as a prerequisite only.
    let check: Check?     // Present on writes. Verify via a fresh read of the same subject.
    var changes: Bool { check != nil }
    var mode: String { changes ? "change" : "read" }
}

struct Catalog: Sendable {
    let tools: [Provider]
    let publicOps: [Operation]
    let all: [String: Operation]

    init(_ tools: [Provider]) throws {
        let ops = tools.flatMap(\.operations)
        guard Set(ops.map(\.id)).count == ops.count, Set(tools.map(\.id)).count == tools.count,
              !ops.isEmpty, ops.count <= 64,
              (tools.map(\.id) + ops.map(\.id) + ops.map(\.goal)).allSatisfy({ !$0.isEmpty && $0 != "skip" })
        else { throw TaskFailure(.invalidInput, "Invalid registry.") }
        self.tools = tools
        publicOps = ops.filter { $0.produces == nil }
        all = Dictionary(uniqueKeysWithValues: ops.map { ($0.id, $0) })
        for op in ops {
            let names = Set(op.inputs.map(\.name))
            guard names.count == op.inputs.count, op.inputs.allSatisfy({
                ($0.values != nil) != ($0.needs != nil) && $0.values?.isEmpty != true
            }) else { throw TaskFailure(.invalidInput, "Invalid inputs for \(op.id).") }
            if let check = op.check {
                guard op.produces == nil, let read = all[check.read], !read.changes,
                      Set(read.inputs.map(\.name)).isSubset(of: names) else {
                    throw TaskFailure(.invalidInput, "Invalid verification for \(op.id).")
                }
            }
        }
    }
}

struct Call: Codable, Sendable {
    let id: String
    let args: [String: String]
}

/// Only the trusted test host implements these operations. There is no shell or URL
/// in this protocol. A request may only name an operation in the current catalog.
struct RemoteOperation: MinieTool {
    let op: Operation

    var descriptor: ToolDescriptor {
        ToolDescriptor(name: op.id, purpose: op.goal, capability: "fixture",
                       maximumRisk: op.changes ? .localMutation : .readOnly,
                       retrySafety: op.changes ? .requiresReconciliation : .readOnly)
    }

    func effects(for arguments: Call) throws -> ToolEffects {
        guard arguments.id == op.id, Set(arguments.args.keys) == Set(op.inputs.map(\.name)),
              op.inputs.allSatisfy({ slot in
                  guard let value = arguments.args[slot.name], !value.isEmpty else { return false }
                  return slot.values?.contains(value) ?? (slot.needs != nil)
              }) else { throw TaskFailure(.invalidInput, "Invalid tool arguments.") }
        return op.changes ? ToolEffects(effects: .localMutation) : .none
    }

    func execute(_ arguments: Call, context: ToolExecutionContext) async throws -> ToolOutcome<String> {
        let value = try Wire.ask("execute", arguments)
        let effects: [EffectRecord] = op.changes
            ? [.init(summary: op.id, effects: .localMutation, outcome: .applied, toolName: op.id)] : []
        return ToolOutcome(value, effects: effects)
    }
}
