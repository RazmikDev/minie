import Foundation
import MinieCore

/// Facts an extraction subagent kept from one large text (`worker.extract`).
struct ExtractOutput: Codable, Hashable, Sendable {
    struct Fact: Codable, Hashable, Sendable {
        var fact: String
        var line: Int?
    }

    var relevant: Bool?
    @Default var facts: LossyArray<Fact>

    /// The findings, attributed to `source` with `:Lnn` when a line is given.
    func extract(source: String) -> Extract {
        let findings = facts.elements.prefix(Extract.maxFacts).compactMap { item -> Finding? in
            let text = item.fact.trimmed
            guard !text.isEmpty else { return nil }
            let line = item.line.flatMap { $0 > 0 ? $0 : nil }
            return Finding(text, source: line.map { "\(source):L\($0)" } ?? source)
        }
        return Extract(relevant: relevant ?? !findings.isEmpty, facts: findings)
    }

    static let schema = StructuredSchema.object(name: "Extract", description: "Facts from the text that help the goal.", properties: [
        .init("relevant", .boolean(), description: "Whether the text contains anything that helps the goal."),
        .init("facts", .array(of: .object(name: "Fact", properties: [
            .init("fact", .string(), description: "One short fact, quoting exact names, values and paths."),
            .init("line", .integer(), description: "Line number the fact comes from, if the text shows one.", isOptional: true),
        ]), maxItems: Extract.maxFacts), description: "At most 8 facts, most important first. Empty if nothing is relevant."),
    ])
}
