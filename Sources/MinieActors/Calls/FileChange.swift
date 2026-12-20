import Foundation
import MinieCore
import MinieTools

/// After the thinker has delegated a change, bind complete, literal instructions to one call.
/// Never infer a missing operand from the worker's goal, a listing or a previous turn.
struct FileChange {
    let call: ToolCall
    var requiresFolder = false
    var rename = false
    var label: String?

    static func parse(_ message: String) -> Self? {
        var text = message.trimmed
        guard text.count <= 512, !text.contains(where: \.isNewline), !text.contains("://") else { return nil }
        let addressed = text.range(of: #"^(?:can|could|would) you "#, options: [.regularExpression, .caseInsensitive])
        if let addressed { text.removeSubrange(addressed) }
        if text.hasSuffix(".") || (addressed != nil && text.hasSuffix("?")) { text.removeLast() }
        // A quoted path is one operand. Reject unmatched quotes and arbitrary trailing instructions.
        let tokens = text.matches(of: #/(?:"[^"]+"|'[^']+'|\x60[^\x60]+\x60),?|[^\s"'\x60]+/#).map { String($0.output) }
        guard tokens.joined(separator: " ") == text else { return nil }
        var words = tokens[...]
        func take(_ choices: String...) -> Bool {
            guard let word = words.first, choices.contains(word.lowercased()) else { return false }
            words = words.dropFirst()
            return true
        }
        func operand(allowComma: Bool = false) -> String? {
            guard var token = words.popFirst() else { return nil }
            if allowComma, token.hasSuffix(",") { token.removeLast() }
            let quoted = token.first.map { "\"'\u{60}".contains($0) } ?? false
            if quoted && token.last != token.first { return nil }
            let value = quoted ? String(token.dropFirst().dropLast()) : token
            guard !value.isEmpty, value == value.trimmed,
                  quoted || value.range(of: #"^[\w./+-]+$"#, options: .regularExpression) != nil else { return nil }
            return value
        }
        _ = take("please")
        if take("in") {
            guard let path = operand(allowComma: true), path.contains(".") else { return nil }
            let replace = take("replace")
            var label: String?
            if !replace {
                guard take("change") else { return nil }
                if words.count > 3 {
                    _ = take("the")
                    guard let end = words.firstIndex(where: { $0.lowercased() == "from" }), end > words.startIndex else { return nil }
                    label = words[..<end].joined(separator: " ")
                    words = words[end...]
                    _ = take("from")
                }
            }
            guard let old = operand(), take(replace ? "with" : "to"), let new = operand(), words.isEmpty else { return nil }
            return FileChange(call: ToolCall(tool: .replaceText, path: path, query: old, content: new), label: label)
        }
        let rename = take("rename")
        let move = !rename && take("move")
        let copyOf = !rename && !move && !take("copy")
        if copyOf {
            guard take("make") || (take("i") && take("need", "want")) else { return nil }
            if take("a") { _ = take("second", "new") }
            else if !take("another") { return nil }
            guard take("copy"), take("of") else { return nil }
        }
        _ = take("the")
        _ = take("file")
        guard let source = operand(), source.contains("."), !source.hasSuffix("/") else { return nil }
        var folder = (!rename && take("into")) || (copyOf && take("in"))
        guard folder || take("to") || (!rename && !move && take("called", "named")) else { return nil }
        let described = !rename && words.count >= 2 && ["folder", "directory"].contains(words.last?.lowercased() ?? "")
        if described { _ = take("the") }
        let unquoted = words.first?.lowercased() ?? ""
        guard !["it", "there", "that", "this", "here", "them"].contains(unquoted) else { return nil }
        guard var destination = operand() else { return nil }
        if described {
            guard take("folder", "directory") else { return nil }
            folder = true
        }
        if !words.isEmpty {
            guard !move && !rename, words.map({ $0.lowercased() }) == ["and", "keep", "the", "original"] else { return nil }
        }
        if rename, !destination.contains("/"), source.contains("/") {
            destination = ((source as NSString).deletingLastPathComponent as NSString).appendingPathComponent(destination)
        }
        return FileChange(call: ToolCall(tool: rename || move ? .moveItem : .copyItem, path: source, destination: destination),
                          requiresFolder: folder, rename: rename)
    }

    /// Once bound, a refusal, conflict or missing source is terminal. A different tool cannot fix it.
    func run(tools: ToolRunner, vetting: CallVetting) async throws -> ActorOutcome<WorkReport> {
        let context = tools.context
        let root = context.workingDirectory
        do {
            let source = CanonicalPath.resolved(call.path, relativeTo: root)
            if !call.path.contains("/"), !FileManager.default.fileExists(atPath: source) {
                let result = try await context.invoke(SearchFilesTool(), .init(root: root, query: call.path, mode: .names))
                let paths = result.value.matches.map(\.path).filter { ($0 as NSString).lastPathComponent == call.path }.sorted()
                if !paths.isEmpty {
                    throw TaskFailure(.invalidInput, "Which path did you mean? Please specify the source path. Matches include \(paths.prefix(5).joined(separator: ", ")).")
                }
            }
            let vetted = try vetting.vet(call).get()
            if !call.destination.isEmpty {
                let target = CanonicalPath.resolved(vetted.destination, relativeTo: root)
                var folder: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: target, isDirectory: &folder)
                if requiresFolder && !(exists && folder.boolValue) { throw TaskFailure(.invalidInput, "Folder \(call.destination) not found.") }
                if exists && folder.boolValue {
                    let final = (target as NSString).appendingPathComponent((source as NSString).lastPathComponent)
                    if rename || FileManager.default.fileExists(atPath: final) {
                        throw TaskFailure(.conflict, "The destination already exists in \(call.destination).")
                    }
                }
            }
            await context.progress(vetted.progressMessage, kind: .tool)
            let result = try await tools.change(vetted, literal: self)
            var report = WorkReport(status: .done, changes: [result.text])
            report.fileResult = result.text
            return ActorOutcome(value: report, sources: result.sources)
        } catch {
            try Task.checkCancellation()
            let failure = error as? TaskFailure ?? TaskFailure(.invalidInput, (error as? CallVetting.Rejection)?.reason ?? "The change failed.")
            var report = WorkReport(status: .partial, problems: [failure.message])
            report.fileResult = failure.message
            return ActorOutcome(value: report, status: .partial, warnings: [TaskWarning(failure.code.rawValue, failure.message)])
        }
    }

    func checkReplacement(in text: String) throws {
        guard let match = text.range(of: call.query),
              text[match.upperBound...].range(of: call.query) == nil,
              label.map({ text[text.lineRange(for: match)].localizedCaseInsensitiveContains($0) }) ?? true else {
            throw TaskFailure(.invalidInput, "Please specify a unique match for \(call.query.debugDescription) in \(call.path).")
        }
    }
}
