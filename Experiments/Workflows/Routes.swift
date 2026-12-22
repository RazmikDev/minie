import Foundation
import MinieCore

struct Route: Sendable {
    let ops: [Operation]
    let seed: String
    let guards: [Operation]

    var id: String { ops.map(\.id).joined(separator: " > ") }
    var terminal: Operation { ops[ops.count - 1] }
}

/// Bind exactly one literal, then follow declared result types to public operations.
/// The model can select a route but cannot supply arguments or assemble its own path.
struct Routes: Sendable {
    let choices: [Route]
    let conditions: [String]
    private let checks: [String: Operation.Check]
    private let request: String

    init(catalog: Catalog, request: String, states: [String: [String]] = [:]) throws {
        let operations = catalog.tools.flatMap(\.operations)
        try Self.validate(catalog, operations: operations, states: states)
        self.request = request

        let literals = operations.flatMap { $0.inputs[0].values ?? [] }
        let matches = Set(literals.filter { Self.mentions($0, in: request) }.map { $0.lowercased() })
        var routes: [Route] = []
        func extend(_ path: [Operation], seed: String) {
            guard let last = path.last else { return }
            if let type = last.produces {
                guard path.count < 4 else { return }
                for next in operations where next.inputs[0].needs == type {
                    guard !path.contains(where: { $0.id == next.id }) else { continue }
                    extend(path + [next], seed: seed)
                }
            } else {
                let guards = last.changes ? catalog.publicOps.filter {
                    !$0.changes && Self.sameDomain($0, last)
                } : []
                routes.append(Route(ops: path, seed: seed, guards: guards))
            }
        }
        if matches.count == 1, let match = matches.first {
            for op in operations {
                if let seed = op.inputs[0].values?.first(where: { $0.lowercased() == match }) {
                    extend([op], seed: seed)
                }
            }
        }
        choices = routes
        var labels: [String: Operation.Check] = [:]
        for read in routes.flatMap(\.guards) {
            for value in states[read.id] ?? [] {
                labels["\(read.id) = \(value)"] = .init(read: read.id, equals: value)
            }
        }
        conditions = labels.keys.sorted()
        checks = labels
    }

    func guardCheck(_ label: String, for route: Route) -> Operation.Check? {
        guard let check = checks[label], route.guards.contains(where: { $0.id == check.read })
        else { return nil }
        return check
    }

    func issues(_ plan: Proposal) -> [String] {
        switch plan.intent {
        case "guide", "explain", "decline":
            return plan.route == "none" && plan.condition == "none"
                ? [] : ["Use none for both route and condition without execution."]
        case "change", "fact": break
        default: return ["Unknown intent."]
        }

        guard let route = choices.first(where: { $0.id == plan.route }) else {
            return [choices.isEmpty ? "No unique reachable target." : "Choose one available route."]
        }
        let change = plan.intent == "change"
        var problems: [String] = []
        if change != route.terminal.changes {
            problems.append("The route's mode must match the intent.")
        }
        if route.terminal.changes && forbidsChange {
            problems.append("Advice or a prohibition does not authorize a change.")
        }
        if plan.condition != "none" {
            guard change && route.terminal.changes else {
                return problems + ["A fact cannot have a change condition."]
            }
            guard let check = guardCheck(plan.condition, for: route) else {
                return problems + ["Choose a condition available for this target."]
            }
            if !conditional { problems.append("No condition was requested.") }
            if matches(#"\b(unless|except (if|when))\b"#)
                || matches(#"\b(if|when|provided|as long as|only while|on condition that)\b[^,;.!?]*\b(not|isn't|aren't|doesn't)\s+\w+"#) {
                problems.append("A single equality check cannot enforce a negated condition.")
            }
            if !Self.mentions(check.equals, in: request) {
                problems.append("The condition value must appear in the request.")
            }
        } else if change && conditional {
            problems.append("A conditional change needs an explicit condition.")
        }
        return problems
    }

    private var conditional: Bool {
        matches(#"\b(if|when|provided|as long as|only while|on condition that|unless)\b"#)
    }

    private var forbidsChange: Bool {
        matches(#"\b(do not|don't|never|no changes|without (making changes|changing anything))\b"#)
            || matches(#"\bhow (to|(do|can|could|would|should) (i|we|you|one))\b"#)
            || matches(#"\b((what|which) (are the )?steps|instructions|tutorial|(walk|talk|guide) me through)\b"#)
            || matches(#"\b((show|tell) me how|what (would happen|happens) if)\b"#)
    }

    private func matches(_ pattern: String) -> Bool {
        let text = request.replacingOccurrences(of: "’", with: "'")
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func mentions(_ value: String, in request: String) -> Bool {
        let literal = NSRegularExpression.escapedPattern(for: value)
        return request.range(of: #"(?<!\w)"# + literal + #"(?!\w)"#,
                             options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func sameDomain(_ lhs: Operation, _ rhs: Operation) -> Bool {
        let a = lhs.inputs[0], b = rhs.inputs[0]
        if let type = a.needs { return b.needs == type }
        return Set(a.values ?? []) == Set(b.values ?? [])
    }

    private static func validate(_ catalog: Catalog, operations: [Operation],
                                 states: [String: [String]]) throws {
        func valid(_ text: String) -> Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        func unique(_ values: [String]) -> Bool {
            !values.isEmpty && values.allSatisfy(valid)
                && Set(values.map { $0.lowercased() }).count == values.count
        }
        let types = Set(operations.compactMap(\.produces))
        for op in operations {
            guard op.inputs.count == 1, let input = op.inputs.first, valid(input.name),
                  valid(op.id), op.id != "none", !op.id.contains(" > "), !op.id.contains(" = "),
                  op.produces.map(valid) ?? true, input.needs.map(types.contains) ?? true,
                  input.values.map(unique) ?? true else {
                throw TaskFailure(.invalidInput, "Invalid unary operation \(op.id).")
            }
        }
        for (id, values) in states {
            guard let read = catalog.all[id], !read.changes, read.produces == nil, unique(values) else {
                throw TaskFailure(.invalidInput, "Invalid states for \(id).")
            }
        }
        for op in operations {
            guard let check = op.check else { continue }
            guard let read = catalog.all[check.read], !read.changes, read.produces == nil,
                  sameDomain(read, op), valid(check.equals),
                  states[read.id]?.contains(check.equals) ?? true else {
                throw TaskFailure(.invalidInput, "Incompatible verification for \(op.id).")
            }
        }
    }
}
