import Darwin
import Foundation
import MinieCore
import MinieTools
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
    runtime.exit(with: try await runtime.run(text, kind: WorkflowKind.chat, input: ChatHandler.Input(forceAgent: options.agent)))

case .summarize(let path, let focus):
    runtime.exit(with: try await runtime.run("Summarize \(path)", kind: WorkflowKind.summarize, input: SummarizeHandler.Input(path: path, focus: focus)))

case .filesList(let path, let includeHidden):
    runtime.exit(with: try await runtime.run("List \(path)", kind: WorkflowKind.listFiles, input: ListDirectoryTool.Arguments(path: path, includeHidden: includeHidden)))

case .filesSearch(let query, let root, let mode, let includeHidden):
    let arguments = SearchFilesTool.Arguments(root: root, query: query, mode: mode, limit: 200, includeHidden: includeHidden)
    runtime.exit(with: try await runtime.run("Search \(root) for \(query)", kind: WorkflowKind.searchFiles, input: arguments))

case .filesInfo(let path):
    runtime.exit(with: try await runtime.run("Info \(path)", kind: WorkflowKind.fileInfo, input: FileInfoTool.Arguments(path: path)))

case .textReplace(let path, let find, let replacement):
    runtime.exit(with: try await runtime.run("Replace text in \(path)", kind: WorkflowKind.replaceText, input: ReplaceTextHandler.Input(path: path, find: find, replacement: replacement)))

case .gitStatus:
    runtime.exit(with: await runtime.run("git status", kind: WorkflowKind.gitStatus))

case .review:
    runtime.exit(with: await runtime.run("Review changes", kind: WorkflowKind.review))

case .exec(let program, let arguments, let timeout):
    let input = ExecTool.Arguments(program: program, arguments: arguments, workingDirectory: runtime.workingDirectory, timeoutSeconds: timeout)
    runtime.exit(with: try await runtime.run("exec \(program)", kind: WorkflowKind.exec, input: input))

case .shell(let line, let timeout):
    let input = ShellTool.Arguments(line: line, workingDirectory: runtime.workingDirectory, timeoutSeconds: timeout)
    runtime.exit(with: try await runtime.run("shell \(line)", kind: WorkflowKind.shell, input: input))

case .fetch(let url, let browser):
    if browser {
        runtime.exit(with: try await runtime.run("Open \(url) in Safari", kind: WorkflowKind.browse, input: BrowserPageTool.Arguments(url: url)))
    }
    runtime.exit(with: try await runtime.run("Fetch \(url)", kind: WorkflowKind.fetch, input: FetchURLTool.Arguments(url: url)))
}
