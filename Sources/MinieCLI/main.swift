import Darwin
import Foundation
import MinieCore
import MinieWorkflows

// Parse before touching the runtime so help/version stay instant (spec §17).
let parsed: (GlobalOptions, Command)
do {
    parsed = try ArgumentParser.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    standardError.write("minie: \(error.description)\nRun 'minie --help' for usage.\n")
    exit(ExitCode.invalidInput)
}
let (options, command) = parsed
let minieVersion = "0.4.0"

switch command {
case .help:
    standardOutput.write(ArgumentParser.help + "\n")
    exit(ExitCode.completed)
case .version:
    standardOutput.write("minie \(minieVersion)\n")
    exit(ExitCode.completed)
default:
    break
}

signal(SIGPIPE, SIG_IGN)
// Fixed facts of this run, captured once at launch and handed to every agent.
let runtime = CLIRuntime(options: options, constants: .capture(interface: command.interface, version: minieVersion))

switch command {
case .help, .version:
    break

case .doctor:
    exit(await Doctor.run(format: options.format, storePath: runtime.store?.database.path, storeError: runtime.storeError))

case .tools:
    exit(await ToolsCommand.run(format: options.format, policy: runtime.policy))

case .chat:
    await ChatLoop.run(runtime)

case .request(var text):
    if let piped = readPipedStdin() {
        text += "\n<data>\n\(piped.text)\n</data>"
        if piped.truncated { standardError.write(Style.yellow("warning: stdin was truncated to 1 MiB") + "\n") }
    }
    // Headless is a one-turn chat: the same chat → thinker → worker path, with an empty conversation.
    runtime.exit(with: try await runtime.run(text, kind: WorkflowKind.chat, input: ChatHandler.Input()))
}
