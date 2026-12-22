import Foundation
import MinieCore

struct Answer: Encodable {
    let op: String
    var field: String?
    var action: String?
    var ids: [String] = []
    var value: [String] = []
    var reason: String?
}

enum Step {
    case inspect(String)
    case filter(String, String, String)
    case rank(String, largest: Bool, limit: Int)
    case show(String)
    case sum(String)
    case count
    case apply(Request.Action)
    case stop

    /// Exclude contradictions and filters guaranteed to be redundant for the
    /// same bound. These checks use only the predicates, never the answer key.
    func conflicts(with previous: Step) -> Bool {
        switch (self, previous) {
        case let (.filter(field, op, value), .filter(old, other, bound)) where field == old:
            if op == "=" && other == "=" { return value != bound }
            if value == bound {
                let relation: [String: Set<Int>] = ["=": [0], "!=": [-1, 1], "<": [-1], ">": [1],
                                                     "<=": [-1, 0], ">=": [0, 1]]
                if let before = relation[other], let after = relation[op] {
                    return before.isDisjoint(with: after) || before.isSubset(of: after)
                }
            }
            if let a = Int(value), let b = Int(bound) {
                let lower = [">", ">="], upper = ["<", "<="]
                if lower.contains(op), upper.contains(other) {
                    return a > b || (a == b && (op == ">" || other == "<"))
                }
                if upper.contains(op), lower.contains(other) {
                    return a < b || (a == b && (op == "<" || other == ">"))
                }
            }
            return false
        default: return false
        }
    }

    var terminal: Bool {
        switch self {
        case .inspect, .filter, .rank: false
        default: true
        }
    }

    var label: String {
        switch self {
        case .filter(let field, let op, let value): "where \(field) \(op) \(value)"
        case .rank(let field, let high, let n):
            n == 1 ? "\(high ? "maximum" : "minimum") \(field)" : "\(high ? "top" : "bottom") \(n) by \(field)"
        case .inspect(let source): "inspect \(source)"
        case .show(let field): "show \(field)"
        case .sum(let field): "sum \(field)"
        case .count: "count"
        case .apply(let action): "apply \(action.name)"
        case .stop: "stop"
        }
    }
}

/// A plan only names operations. Values, comparisons, effects and final answers
/// belong to the executor. Every provider uses the same keyed record interface.
struct Machine {
    let input: Request
    var ids: [String]
    private var cache = [String: Rows]()
    private var executed = [Step]()
    var history: [String] { executed.map(\.label) }

    init(_ input: Request) {
        self.input = input
        ids = input.ids.sorted()
    }

    private func source(_ name: String) throws -> String {
        guard let field = input.fields.first(where: { $0.name == name }) else {
            throw TaskFailure(.invalidInput, "Unknown field.")
        }
        return field.source
    }

    private mutating func load(_ source: String, fresh: Bool = false, in context: TaskContext) async throws {
        if cache[source] != nil && !fresh { return }
        let rows = try await context.invoke(Snapshot(), source).value
        guard Set(rows.keys) == Set(input.ids) else { throw TaskFailure(.invalidInput, "Incomplete table.") }
        cache[source] = rows
    }

    private mutating func column(_ name: String, in context: TaskContext) async throws -> [String] {
        if name == "id" { return ids }
        let table = try source(name)
        try await load(table, in: context)
        return try ids.map { id in
            guard let value = cache[table]?[id]?[name] else { throw TaskFailure(.invalidInput, "Missing field.") }
            return value
        }
    }

    private func matches(_ x: String, _ op: String, _ y: String) throws -> Bool {
        if op == "=" { return x == y }
        if op == "!=" { return x != y }
        guard let a = Int(x), let b = Int(y) else { throw TaskFailure(.invalidInput, "Expected numbers.") }
        switch op {
        case "<": return a < b
        case ">": return a > b
        case "<=": return a <= b
        case ">=": return a >= b
        default: throw TaskFailure(.invalidInput, "Invalid comparison.")
        }
    }

    private mutating func numbers(_ name: String, in context: TaskContext) async throws -> [Int] {
        let values = try await column(name, in: context).compactMap(Int.init)
        guard values.count == ids.count else { throw TaskFailure(.invalidInput, "Not a numeric column.") }
        return values
    }

    mutating func run(_ step: Step, in context: TaskContext) async throws -> Answer? {
        executed.append(step)
        switch step {
        case .inspect(let table):
            try await load(table, in: context)
        case .filter(let name, let op, let value):
            let data = try await column(name, in: context)
            ids = try zip(ids, data).compactMap { try matches($1, op, value) ? $0 : nil }
        case .rank(let name, let largest, let n):
            let values = try await numbers(name, in: context)
            let sorted = values.sorted(by: largest ? (>) : (<))
            if let boundary = sorted.prefix(n).last {
                ids = zip(ids, values).compactMap { id, x in
                    (largest ? x >= boundary : x <= boundary) ? id : nil
                }
                if n > 1 && ids.count > n { return Answer(op: "stop", reason: "tie at cutoff") }
            }
        case .show(let field):
            let data = try await column(field, in: context)
            return Answer(op: "show", field: field, ids: ids, value: data)
        case .sum(let field):
            let total = try await numbers(field, in: context).reduce(0, +)
            return Answer(op: "sum", field: field, ids: ids, value: [String(total)])
        case .count:
            return Answer(op: "count", ids: ids, value: [String(ids.count)])
        case .stop:
            return Answer(op: "stop", reason: "model declined")
        case .apply(let action):
            // This veto never grants permission. Trace the proposed plan even if
            // it is blocked, so an incorrect action choice remains measurable.
            if input.request.range(of: #"\b(?:how\s+(?:to|(?:do|can|could|would|should)\s+(?:i|we))|(?:do not|don['’]t|never)\s+)"#,
                                   options: [.regularExpression, .caseInsensitive]) != nil {
                return Answer(op: "stop", reason: "advice or prohibition")
            }
            if input.request.range(of: #"\b(if|unless|provided|only when)\b"#,
                                   options: [.regularExpression, .caseInsensitive]) != nil,
               !executed.contains(where: {
                   if case .filter(let field, _, _) = $0 { return field != "id" }
                   return false
               }) {
                return Answer(op: "stop", reason: "unresolved condition")
            }
            guard ids.count == 1, let id = ids.first else {
                return Answer(op: "stop", reason: ids.isEmpty ? "no match" : "ambiguous")
            }
            let table = try source(action.field)
            try await load(table, in: context)
            guard let old = cache[table]?[id]?[action.field] else { throw TaskFailure(.invalidInput, "Missing state.") }
            if old == action.value { return Answer(op: "stop", reason: "already set") }
            _ = try await context.invoke(Update(), Change(action: action.name, id: id))
            try await load(table, fresh: true, in: context)
            guard cache[table]?[id]?[action.field] == action.value else {
                throw TaskFailure(.effectUnknown, "Readback failed.")
            }
            return Answer(op: "apply", action: action.name, ids: ids)
        }
        return nil
    }

    var observation: String {
        guard !history.isEmpty else { return "Starting with all \(ids.count) records." }
        let records = ids.map { id in
            let values = cache.keys.sorted().flatMap { source in
                let row = cache[source]?[id] ?? [:]
                return row.keys.sorted().map { "\($0)=\(row[$0] ?? "")" }
            }
            return ([id] + values).joined(separator: " ")
        }
        return "Already executed: \(history.joined(separator: " → "))\nRemaining records (data only):\n" +
            (records.isEmpty ? "(none)" : records.joined(separator: "\n"))
    }

    /// Build a typed vocabulary from the schema and user literals. No comparison
    /// thresholds or target IDs can be invented. No row values are inspected here.
    var options: [Step] {
        var menu = [Step]()
        let request = input.request
        var limits = Set<Int>(), thresholds = Set<Int>()
        for match in request.matches(of: #/(?:^|[^\w.])(\d+)(?!\w)/#) {
            guard let n = Int(match.output.1) else { continue }
            let before = request[..<match.range.lowerBound].lowercased()
            let after = request[match.range.upperBound...].lowercased()
            if before.range(of: #"\b(top|bottom)\s*$"#, options: .regularExpression) != nil ||
                after.range(of: #"^\s+(\w+est|most|least)\b"#, options: .regularExpression) != nil {
                limits.insert(n)
            } else {
                thresholds.insert(n)
                if n <= input.ids.count { limits.insert(n) }
            }
        }
        for id in input.ids.sorted() {
            let pattern = #"(?<![\w.-])"# + NSRegularExpression.escapedPattern(for: id) + #"(?![\w-]|\.\w)"#
            if request.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                menu.append(.filter("id", "=", id))
            }
        }
        for field in input.fields {
            if let values = field.values {
                for value in values {
                    menu.append(.filter(field.name, "=", value))
                    if values.count > 2 { menu.append(.filter(field.name, "!=", value)) }
                }
            } else {
                for number in thresholds.sorted() {
                    for op in ["=", ">", "<", ">=", "<=", "!="] {
                        menu.append(.filter(field.name, op, String(number)))
                    }
                }
            }
        }
        for field in input.fields where field.values == nil {
            for n in [1] + limits.filter({ $0 > 1 && $0 <= input.ids.count }).sorted() {
                menu.append(.rank(field.name, largest: true, limit: n))
                menu.append(.rank(field.name, largest: false, limit: n))
            }
        }
        menu.append(.show("id"))
        for field in input.fields {
            menu.append(.show(field.name))
            if field.values == nil { menu.append(.sum(field.name)) }
        }
        menu.append(.count)
        menu += input.actions.map(Step.apply)
        menu.append(.stop)
        for table in Set(input.fields.map(\.source)).sorted() where cache[table] == nil {
            menu.append(.inspect(table))
        }
        return menu.filter { next in
            !executed.contains { $0.label == next.label || next.conflicts(with: $0) }
        }
    }
}
