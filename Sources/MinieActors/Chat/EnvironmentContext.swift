import Foundation
import MinieCore
import MinieTools

/// Trusted, deterministic facts about this session, "now", this Mac and its language/region, gathered through the
/// dispatcher so each lookup is counted and observable. A failed lookup is simply left out; it never fails the answer.
struct EnvironmentContext {
    var lines: [String]
    var sources: [SourceReference]

    private static let computerTerms: Set<String> = [
        "mac", "macs", "macbook", "imac", "computer", "machine", "laptop", "desktop", "chip", "cpu", "processor",
        "cores", "core", "memory", "ram", "disk", "storage", "ssd", "battery", "charging", "plugged", "macos",
        "uptime", "hardware", "specs", "specifications", "thermal",
    ]

    /// Computer facts cost a lookup and prompt tokens, so they are gathered only when the conversation is about this Mac.
    static func asksAboutComputer(_ request: String, history: [ChatTurn]) -> Bool {
        let recent = ([request] + history.suffix(2).filter { $0.role == .user }.map(\.text)).joined(separator: " ")
        let words = recent.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return words.contains { computerTerms.contains(String($0)) }
    }

    static func gather(_ context: TaskContext, message: String, history: [ChatTurn]) async -> EnvironmentContext {
        var facts = EnvironmentContext(lines: ["Session: " + context.constants.summary()], sources: [])
        await facts.add(ClockTool(), .init(), context) { "Current date and time: " + $0.summary }
        await facts.add(LocaleInfoTool(), .init(), context) { "Language and region settings: " + $0.summary }
        await facts.add(DateResolverTool(), .init(text: message), context) {
            $0.dates.isEmpty ? nil : "Dates mentioned in the request, already resolved (use these exactly): " + $0.summary + "."
        }
        if asksAboutComputer(message, history: history) {
            await facts.add(ComputerInfoTool(), .init(), context) { "Computer: " + $0.summary }
        }
        return facts
    }

    /// One lookup: the tool's output becomes a line (or nothing) and its sources are kept.
    private mutating func add<Tool: MinieTool>(_ tool: Tool, _ arguments: Tool.Arguments, _ context: TaskContext, line: (Tool.Output) -> String?) async {
        guard let outcome = try? await context.invoke(tool, arguments), let text = line(outcome.value) else { return }
        lines.append(text)
        sources += outcome.sources
    }
}
