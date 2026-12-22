import Foundation

/// A golden scenario: a folder, a request and what must be true afterwards. The same declaration drives the
/// evaluation against the real model (`minie-eval run`), the demo folder (`setup`) and the promo recording (`tape`).
struct Scenario: Sendable {
    enum Group: String, CaseIterable, Sendable {
        case files, git, extraction
    }

    let name: String
    let group: Group
    let request: String
    /// Options before the request, such as `--online`.
    var options: [String] = []
    /// The request needs approval; without it, being asked is a failure.
    var asks = false
    /// Answer every approval with no instead of yes.
    var deny = false
    let fixture: @Sendable (Fixture) throws -> Void
    let checks: [Check]

    /// Recordings and checked runs answer the same way, including unexpected prompts.
    var approvalAnswer: String { asks && !deny ? "y" : "n" }

    /// Every check that applies, with the approvals rule first.
    var allChecks: [Check] {
        (asks ? [] : [.asksNothing]) + checks
    }
}

/// What one run of `minie` left behind.
struct Outcome: Sendable {
    let folder: String
    let exitCode: Int32
    let status: String
    let reply: String
    /// Files the result cites, as paths relative to the folder.
    let fileSources: [String]
    let prompts: Int
    /// Everything `minie` wrote to its terminal: progress and approval prompts.
    let transcript: String
    let seconds: Double
}

/// One behaviour a scenario must show. `test` returns nil when it holds, else what was found instead.
struct Check: Sendable {
    let label: String
    let test: @Sendable (Outcome) -> String?

    static let asksNothing = Check(label: "asks for no approval") { $0.prompts == 0 ? nil : "asked \($0.prompts) time(s)" }

    static func exits(_ code: Int32) -> Check {
        Check(label: "exits with \(code)") { $0.exitCode == code ? nil : "exit \($0.exitCode), status \($0.status)" }
    }

    static func asks(atLeast count: Int) -> Check {
        Check(label: "asks for approval") { $0.prompts >= count ? nil : "asked \($0.prompts) time(s)" }
    }

    static func file(_ path: String, contains words: [String] = []) -> Check {
        Check(label: words.isEmpty ? "\(path) exists" : "\(path) mentions \(words.joined(separator: ", "))") { outcome in
            guard let text = try? String(contentsOfFile: outcome.folder + "/" + path, encoding: .utf8) else { return "\(path) is missing" }
            let missing = words.filter { !text.localizedCaseInsensitiveContains($0) }
            return missing.isEmpty ? nil : "no \(missing.joined(separator: ", ")) in \(path)"
        }
    }

    /// Each word appears exactly once: a change was made once, not repeated.
    static func file(_ path: String, containsOnce words: [String]) -> Check {
        Check(label: "\(path) lists \(words.joined(separator: ", ")) once each") { outcome in
            guard let text = try? String(contentsOfFile: outcome.folder + "/" + path, encoding: .utf8) else { return "\(path) is missing" }
            let wrong = words.compactMap { word -> String? in
                let count = text.lowercased().components(separatedBy: word.lowercased()).count - 1
                return count == 1 ? nil : "\(word) \(count)×"
            }
            return wrong.isEmpty ? nil : wrong.joined(separator: ", ") + " in \(path)"
        }
    }

    static func file(_ path: String, lacks word: String) -> Check {
        Check(label: "\(path) no longer mentions \(word)") { outcome in
            let text = (try? String(contentsOfFile: outcome.folder + "/" + path, encoding: .utf8)) ?? ""
            return text.localizedCaseInsensitiveContains(word) ? "\(path) still mentions \(word)" : nil
        }
    }

    static func missing(_ path: String) -> Check {
        Check(label: "\(path) is gone") { FileManager.default.fileExists(atPath: $0.folder + "/" + path) ? "\(path) still exists" : nil }
    }

    /// The reply names each item, where an item is met by any of its spellings.
    static func mentions(_ items: [String]...) -> Check {
        Check(label: "reply mentions " + items.map { $0[0] }.joined(separator: ", ")) { outcome in
            let missing = items.filter { spellings in !spellings.contains { outcome.reply.localizedCaseInsensitiveContains($0) } }
            return missing.isEmpty ? nil : "reply lacks " + missing.map { $0[0] }.joined(separator: ", ")
        }
    }

    static func cites(_ path: String) -> Check {
        Check(label: "cites \(path)") { $0.fileSources.contains(path) ? nil : "sources: \($0.fileSources.joined(separator: ", "))" }
    }

    /// `git ARGUMENTS` in the folder prints something containing `text` (or nothing, when `text` is empty).
    static func git(_ arguments: [String], shows text: String, label: String) -> Check {
        Check(label: label) { outcome in
            let output = (try? Fixture(outcome.folder).git(arguments)) ?? "git failed"
            let holds = text.isEmpty ? output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : output.localizedCaseInsensitiveContains(text)
            return holds ? nil : "git \(arguments.joined(separator: " ")): \(output.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
    }
}
