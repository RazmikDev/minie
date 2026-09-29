import Darwin
import Foundation
import MinieCore
import MinieWorkflows

/// `minie` (or `minie chat`): one session per turn, Ctrl-C cancels the turn not the chat. The conversation lives
/// here, in a `ChatSession`; the chat agent gets it as input each turn and never sees raw tool output. After each
/// turn the chat's own context is shown against the model's window.
enum ChatLoop {
    static func run(_ runtime: CLIRuntime) async -> Never {
        guard isatty(STDIN_FILENO) == 1 else {
            standardError.write("minie chat needs an interactive terminal; for a one-time action use 'minie \"request\"'.\n")
            exit(ExitCode.invalidInput)
        }
        standardError.write(Style.dim("Minie chat — on-device. /reset clears context, /exit quits, Ctrl-C cancels an answer.") + "\n")
        var session = ChatSession()
        while true {
            standardError.write(Style.bold("› "))
            guard let line = await readInputLine() else { break }
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { continue }
            if text == "/exit" || text == "/quit" { break }
            if text == "/reset" {
                session.reset()
                standardError.write(Style.dim("context cleared") + "\n")
                continue
            }
            guard let result = try? await runtime.run(text, kind: WorkflowKind.chat, input: session.input(forceAgent: runtime.options.agent)) else { continue }
            if session.record(message: text, result: result) != nil, let use = session.contextUse {
                standardError.write(contextLine(use) + "\n")
            }
        }
        exit(ExitCode.completed)
    }

    /// "context 812 / 4096 tokens · 20%": dim, yellow once the chat's prompt budget is used up (later turns leave
    /// older history and memory out). "≈" marks Minie's estimate when the model reported no counts.
    static func contextLine(_ use: ContextUse) -> String {
        let percent = Int((use.fraction * 100).rounded())
        let line = "context \(use.estimated ? "≈" : "")\(use.tokens) / \(use.window) tokens · \(percent)%"
        return use.isNearlyFull ? Style.yellow(line) : Style.dim(line)
    }
}
