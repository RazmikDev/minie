import Foundation
import MinieCore

// Conditional experiment. The caller has already selected file search (e.g. a Find command).
// Never use this as a measure of how reliably the model chooses the task family.
extension Focused {
    func searchPlan(_ context: TaskContext, folders: [String]) async throws -> Plan {
        let text = context.request.text
        let spans = try Self.spans(text).dropFirst()
        let literals = spans.filter {
            text.contains("\"\($0)\"") || text.contains("\u{60}\($0)\u{60}") ||
                $0.contains(".") || $0.contains("*") || $0.contains(where: \.isNumber)
        }
        // Never ask the model to retype a single explicit pattern. Leave free text available
        // for unquoted phrases, which may span several words.
        let fixedQuery = literals.count == 1 ? literals.first : nil
        let query = StructuredSchema.Property("query", .string(), description: "Search term copied literally from the request.")
        let scope = StructuredSchema.Property("folder", .string(choices: folders), description: "Folder to search, . means everywhere.")
        let mode = StructuredSchema.Property("operation", .string(choices: ["filename", "contents"]),
                                             description: "Match file names or look inside files.")
        var fields = [mode]
        if fixedQuery == nil { fields.append(query) }
        if folders.count > 1 { fields.append(scope) }
        let prompt = ModelRequest(templateID: "experiment.search", instructions: """
            Extract a file search. Choose filename for a name, extension, wildcard or part of a name.
            Choose contents for mentions, occurrences or text inside documents.
            Examples:
            Show paths matching *.png → filename
            Files with tax in their name → filename
            Where is 19A mentioned? → contents
            Which documents contain book.pdf? → contents
            """, prompt: text, maximumResponseTokens: 100, temperature: 0)
        let value = try await context.generateStructured(prompt, schema: .object(name: "Search", properties: fields))
        var plan = try value.decode(Plan.self)
        if let fixedQuery { plan.query = fixedQuery }
        return plan
    }
}
