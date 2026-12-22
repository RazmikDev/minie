import Foundation
import MinieCore
import MinieActors

/// Turns a session's final value into text for a person, by decoding the typed outputs the handlers produce.
enum ResultRendering {
    /// The chat returns a `Reply` (interactive and headless alike); only its text is for the user.
    static func reply(_ value: ResultValue?) -> String? {
        value?.decoded(Reply.self)?.reply
    }

    static func render(_ value: ResultValue) -> String {
        if let reply = reply(value) { return reply }
        switch value {
        case .text(let text):
            return text
        case .structured(let json):
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return (try? String(decoding: encoder.encode(json), as: UTF8.self)) ?? "\(json)"
        }
    }

    /// Warnings, errors, effects, sources and the closing status line, all on stderr.
    static func footer(_ result: SessionResult, tree: Bool = false) {
        let answer = tree ? reply(result.output) : nil
        for warning in result.warnings {
            if warning.message == answer { continue }
            standardError.write(Style.yellow("warning: \(warning.message)") + "\n")
        }
        for failure in result.failures {
            standardError.write(Style.red("error [\(failure.code.rawValue)]: \(failure.message)") + "\n")
        }
        for effect in result.effects where effect.outcome != .notApplied {
            if effect.outcome == .applied, answer == effect.summary || answer == effect.summary + "." {
                standardError.write(Style.green("✓ Change applied") + "\n")
                continue
            }
            // Green only for a change that was applied and verified; an untracked effect stays dim.
            let line = effect.outcome == .applied ? Style.green("changed: \(effect.summary)") : Style.dim("effects not tracked: \(effect.summary)")
            standardError.write(line + "\n")
        }
        let fileSources = result.sources.filter { $0.kind == .file }
        if !fileSources.isEmpty {
            let list = fileSources.map { source in
                "\((source.identity as NSString).lastPathComponent)\(source.locator.map { ":\($0)" } ?? "")"
            }
            standardError.write(Style.dim("sources: \(list.joined(separator: ", "))") + "\n")
        }
        guard !tree else { return }
        if result.status == .cancelled {
            standardError.write(Style.dim("cancelled") + "\n")
        } else if result.usage.generations > 0, standardError.isTerminal {
            let seconds = String(format: "%.1f", result.usage.elapsed.seconds)
            standardError.write(Style.dim("\(result.status.rawValue) · on-device · \(result.usage.generations) generation(s) · \(seconds)s") + "\n")
        }
    }
}
