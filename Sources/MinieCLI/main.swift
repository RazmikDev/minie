import Darwin
import Foundation
import MinieCore
import MinieModels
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
// Fixed facts of this run, captured once at launch and handed to every agent.
let minieVersion = "0.1.0-dev"
let constants = RuntimeConstants.capture(interface: { if case .chat = command { return .chat }; return .cli }(), version: minieVersion)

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

// MARK: - Runtime composition

let ownerID = "pid-\(getpid())"
var storeError: String?
let store: SQLiteStore? = {
    do {
        let store = try SQLiteStore(path: try SQLiteStore.defaultURL().path)
        try store.recoverInterruptedSessions()
        return store
    } catch {
        storeError = "\(error)"
        return nil
    }
}()

let interactive = !options.nonInteractive && TerminalPrompter.isAvailable
let dispatcher = Dispatcher(environment: RuntimeEnvironment(
    handlers: Workflows.handlers(),
    model: AppleModelClient(),
    prompter: interactive ? TerminalPrompter() : nil,
    sessionStore: store,
    grantStore: store,
    ownerID: ownerID,
    constants: constants
))

let workingDirectory = constants.workingDirectory
let policy = SessionPolicy(
    profile: options.profile,
    network: options.offline ? .offline : .askBeforeAccess,
    offline: options.offline,
    readOnly: options.readOnly,
    workspaceRoots: [workingDirectory],
    interactive: interactive
)

// MARK: - Signals

let signals = SignalController { session in
    Task { await dispatcher.cancel(session) }
}
signals.install()

func runSession(_ text: String, kind: TaskKind, input: JSONValue = .null) async -> SessionResult {
    let sessionID = SessionID()
    signals.begin(sessionID)
    defer { signals.end() }
    let renderer = EventRenderer(format: options.format) {
        // Closed output pipe cancels the session and suppresses further writes (spec §10.2).
        Task { await dispatcher.cancel(sessionID) }
    }
    let request = SessionRequest(text: text, rootKind: kind, input: input, interface: .cli, workingDirectory: workingDirectory)
    let result = await dispatcher.run(request, policy: policy, sessionID: sessionID, sink: renderer)
    await renderer.finish(result)
    return result
}

func finish(_ result: SessionResult) -> Never {
    exit(ExitCode.of(result, signal: signals.lastSignal))
}

// MARK: - Commands

switch command {
case .help, .version:
    break

case .doctor:
    exit(await Doctor.run(format: options.format, storePath: store?.database.path, storeError: storeError))

case .request(var text):
    if let piped = readPipedStdin() {
        text += "\n<data>\n\(piped.text)\n</data>"
        if piped.truncated { standardError.write(Style.yellow("warning: stdin was truncated to 1 MiB") + "\n") }
    }
    finish(await runSession(text, kind: WorkflowKind.respond, input: try JSONValue.encode(RespondHandler.Input(forceAgent: options.agent))))

case .summarize(let path, let focus):
    let input = try JSONValue.encode(SummarizeHandler.Input(path: path, focus: focus))
    finish(await runSession("Summarize \(path)", kind: WorkflowKind.summarize, input: input))

case .filesList(let path, let includeHidden):
    let input = try JSONValue.encode(ListDirectoryTool.Arguments(path: path, includeHidden: includeHidden))
    finish(await runSession("List \(path)", kind: WorkflowKind.listFiles, input: input))

case .filesSearch(let query, let root, let names, let includeHidden):
    let input = try JSONValue.encode(SearchFilesTool.Arguments(root: root, query: query, mode: names ? .names : .contents, limit: 200, includeHidden: includeHidden))
    finish(await runSession("Search \(root) for \(query)", kind: WorkflowKind.searchFiles, input: input))

case .filesInfo(let path):
    let input = try JSONValue.encode(FileInfoTool.Arguments(path: path))
    finish(await runSession("Info \(path)", kind: WorkflowKind.fileInfo, input: input))

case .textReplace(let path, let find, let replacement):
    let input = try JSONValue.encode(ReplaceTextHandler.Input(path: path, find: find, replacement: replacement))
    finish(await runSession("Replace text in \(path)", kind: WorkflowKind.replaceText, input: input))

case .gitStatus:
    finish(await runSession("git status", kind: WorkflowKind.gitStatus))

case .review:
    finish(await runSession("Review changes", kind: WorkflowKind.review))

case .exec(let program, let arguments):
    let input = try JSONValue.encode(ExecTool.Arguments(program: program, arguments: arguments, workingDirectory: workingDirectory))
    finish(await runSession("exec \(program)", kind: WorkflowKind.exec, input: input))

case .chat:
    guard isatty(STDIN_FILENO) == 1 else {
        standardError.write("minie chat needs an interactive terminal; use 'minie \"request\"' in pipelines.\n")
        exit(ExitCode.invalidInput)
    }
    standardError.write(Style.dim("Minie chat — on-device. /reset clears context, /exit quits, Ctrl-C cancels an answer.") + "\n")
    // The chat agent's own context: recent turns plus compact memory of work done, never raw tool output.
    var history: [ChatTurn] = []
    var memory: [String] = []
    while true {
        standardError.write(Style.bold("› "))
        guard let line = await readInputLine() else { break }
        let text = line.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { continue }
        if text == "/exit" || text == "/quit" { break }
        if text == "/reset" {
            history.removeAll()
            memory.removeAll()
            standardError.write(Style.dim("context cleared") + "\n")
            continue
        }
        let input = try JSONValue.encode(RespondHandler.Input(history: history, memory: memory, forceAgent: options.agent))
        let result = await runSession(text, kind: WorkflowKind.respond, input: input)
        if result.status == .completed || result.status == .partial, case .structured(let value)? = result.output,
           let answer = value["reply"]?.stringValue
        {
            history.append(ChatTurn(role: .user, text: text))
            history.append(ChatTurn(role: .assistant, text: answer))
            if history.count > 20 { history.removeFirst(history.count - 20) }
            if let remembered = value["memory"]?.stringValue {
                memory.append(remembered)
                if memory.count > 12 { memory.removeFirst(memory.count - 12) }
            }
        }
    }
    exit(ExitCode.completed)
}
