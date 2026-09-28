import Darwin
import Foundation
import MinieCore
import MinieWorkflows

/// `minie chat`: one session per turn, Ctrl-C cancels the turn not the chat. The conversation lives here, in a
/// `ChatSession`; the chat agent gets it as input each turn and never sees raw tool output.
enum ChatLoop {
    static func run(_ runtime: CLIRuntime) async -> Never {
        guard isatty(STDIN_FILENO) == 1 else {
            standardError.write("minie chat needs an interactive terminal; use 'minie \"request\"' in pipelines.\n")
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
            session.record(message: text, result: result)
        }
        exit(ExitCode.completed)
    }
}
