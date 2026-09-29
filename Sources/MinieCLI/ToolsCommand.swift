import Foundation
import MinieCore
import MinieWorkflows

/// `minie tools`: the same catalog `list_tools` gives the model, for this session's options, without the model.
enum ToolsCommand {
    static func run(format: OutputFormat, policy: SessionPolicy) async -> Int32 {
        let catalog = await ToolCatalog.current(policy: policy)
        switch format {
        case .json, .jsonl:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            struct Report: Encodable { var schemaVersion = 1; var families: [ToolCatalog.Family] }
            if let data = try? encoder.encode(Report(families: catalog.families)) {
                standardOutput.write(String(decoding: data, as: UTF8.self) + "\n")
            }
        case .text, .markdown:
            standardOutput.write(render(catalog))
        }
        return ExitCode.completed
    }

    /// Doctor-style lines: a mark, the family (on its first line) and tools that run alike, then how they run.
    static func render(_ catalog: ToolCatalog) -> String {
        let width = catalog.families.map(\.name.count).max() ?? 8
        let indent = String(repeating: " ", count: width + 4)
        return catalog.families.map { family in
            family.groups.enumerated().map { index, group in
                let name = (index == 0 ? family.name : "").padding(toLength: width, withPad: " ", startingAt: 0)
                return "\(mark(group.availability)) \(name)  \(group.tools.joined(separator: ", "))\n\(indent)\(group.availability.label.lowercased()): \(group.detail)\n"
            }.joined()
        }.joined()
    }

    static func mark(_ availability: ToolCatalog.Availability) -> String {
        switch availability {
        case .available, .approval: "✓"
        case .limited: "·"
        case .blocked: "✗"
        }
    }
}
