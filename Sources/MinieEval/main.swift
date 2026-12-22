import Foundation

/// `minie-eval`: check and record the same scenarios against a local model.
let usage = """
minie-eval — golden scenarios for Minie, run against a local model

USAGE
  minie-eval list                      Every scenario, by group
  minie-eval run [NAME|GROUP ...]      Run scenarios (all by default) and check their behaviour
      --runs N                         Run each N times and report how often it passed (default 1)
      --model TAG                      Use an installed Ollama model (default: Apple on device)
      --minie PATH                     The minie binary (default: next to minie-eval)
      --verbose                        Show minie's terminal output for failed runs
  minie-eval setup NAME [FOLDER]       Build a scenario's folder and print its path
  minie-eval tape NAME [OUTPUT] [--model TAG]
                                       Print a VHS tape of the decision tree (OUTPUT default NAME.gif)
  minie-eval drive y|n COMMAND ...     Run COMMAND in a terminal, answering each approval after a pause
                                       (what the tapes use, so a recording answers however many are asked)

Build first with `swift build`. The default model needs Apple Intelligence.
"""

enum Mark {
    static let color = isatty(STDOUT_FILENO) == 1 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
    static func paint(_ text: String, _ code: String) -> String { color ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text }
    static let pass = paint("✓", "32")
    static let fail = paint("✗", "31")
    static let partly = paint("·", "33")
    static func dim(_ text: String) -> String { paint(text, "2") }
}

let binaries = URL(filePath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent().path(percentEncoded: false).trimmingSuffix("/")
let evaluator = binaries + "/minie-eval"

func scenarios(_ names: [String]) throws -> [Scenario] {
    guard !names.isEmpty else { return Scenarios.all }
    return try names.flatMap { name -> [Scenario] in
        if let group = Scenario.Group(rawValue: name) { return Scenarios.all.filter { $0.group == group } }
        guard let scenario = Scenarios.named(name) else { throw EvalError("no scenario or group named \(name); see `minie-eval list`") }
        return [scenario]
    }
}

func list() {
    for group in Scenario.Group.allCases {
        print(group.rawValue)
        for scenario in Scenarios.all where scenario.group == group {
            print("  \(scenario.name.padding(toLength: 20, withPad: " ", startingAt: 0)) \(Mark.dim(scenario.request))")
        }
    }
}

/// The tag is also typed into a shell in the recording. Keep it a single, literal argument.
func takeModel(from arguments: inout [String]) throws -> String? {
    guard let index = arguments.firstIndex(of: "--model") else { return nil }
    guard index + 1 < arguments.count,
          arguments[index + 1].wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9._:/-]*/#) != nil
    else { throw EvalError("expected --model followed by an installed Ollama tag") }
    let tag = arguments[index + 1]
    arguments.removeSubrange(index ... index + 1)
    return tag
}

func run(_ arguments: [String]) async throws -> Int32 {
    var arguments = arguments
    let model = try takeModel(from: &arguments)
    var names: [String] = []
    var runs = 1
    var minie = binaries + "/minie"
    var verbose = false
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        index += 1
        switch argument {
        case "--runs":
            guard index < arguments.count, let count = Int(arguments[index]), count > 0 else { throw EvalError("--runs needs a positive number") }
            runs = count
            index += 1
        case "--minie":
            guard index < arguments.count else { throw EvalError("--minie needs a path") }
            minie = arguments[index]
            index += 1
        case "--verbose":
            verbose = true
        default:
            names.append(argument)
        }
    }
    guard FileManager.default.isExecutableFile(atPath: minie) else { throw EvalError("\(minie) not found; build it with `swift build`") }

    var passedAll = true
    for scenario in try scenarios(names) {
        var passes = 0
        var failures: [(run: Int, reasons: [String], outcome: Outcome)] = []
        var seconds = 0.0
        for attempt in 1 ... runs {
            let outcome = try await Session.run(scenario, minie: minie, model: model, timeout: .seconds(240))
            seconds += outcome.seconds
            let reasons = scenario.allChecks.compactMap { check in check.test(outcome).map { "\(check.label): \($0)" } }
            if reasons.isEmpty { passes += 1 } else { failures.append((attempt, reasons, outcome)) }
            try? FileManager.default.removeItem(atPath: outcome.folder)
        }
        let mark = passes == runs ? Mark.pass : passes == 0 ? Mark.fail : Mark.partly
        let rate = runs == 1 ? "" : " \(passes)/\(runs)"
        print("\(mark) \(scenario.name.padding(toLength: 20, withPad: " ", startingAt: 0))\(rate) \(Mark.dim(String(format: "%.0fs", seconds / Double(runs))))")
        for failure in failures {
            for reason in failure.reasons { print(Mark.dim("    \(runs == 1 ? "" : "run \(failure.run): ")\(reason)")) }
            if !failure.outcome.reply.isEmpty { print(Mark.dim("    reply: \(failure.outcome.reply.replacingOccurrences(of: "\n", with: " ").prefix(300))")) }
            if verbose { print(failure.outcome.transcript.split(separator: "\n").map { "    | " + $0 }.joined(separator: "\n")) }
        }
        passedAll = passedAll && passes == runs
    }
    return passedAll ? 0 : 1
}

// One line per scenario as it finishes, also into a pipe or a log.
setvbuf(stdout, nil, _IOLBF, 0)

do {
    var arguments = Array(CommandLine.arguments.dropFirst())
    let command = arguments.isEmpty ? "help" : arguments.removeFirst()
    switch command {
    case "list":
        list()
    case "run":
        exit(try await run(arguments))
    case "setup":
        guard let name = arguments.first, let scenario = Scenarios.named(name) else { throw EvalError("setup needs a scenario name") }
        let fixture = try Fixture.create(at: arguments.dropFirst().first, name: name)
        try scenario.fixture(fixture)
        print(fixture.root)
    case "tape":
        guard let name = arguments.first, let scenario = Scenarios.named(name) else { throw EvalError("tape needs a scenario name") }
        var rest = Array(arguments.dropFirst())
        let model = try takeModel(from: &rest)
        let output = rest.first ?? "\(name).gif"
        guard rest.count <= 1, !output.hasPrefix("--"), !output.isEmpty,
              !output.contains(where: { $0 == "\"" || $0 == "\\" || $0.isNewline })
        else { throw EvalError("expected a single output path for the VHS recording") }
        print(Tape.render(scenario, evaluator: evaluator, binaries: binaries, output: output, model: model))
    case "drive":
        guard arguments.count >= 2, ["y", "n"].contains(arguments[0]) else { throw EvalError("drive needs y or n and a command") }
        var size = winsize()
        let columns = ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0 && size.ws_col > 0 ? Int(size.ws_col) : 100
        let run = try await PseudoTerminal.run(Array(arguments.dropFirst()), environment: ["COLUMNS": String(columns)], answer: arguments[0], pause: .milliseconds(1500)) { chunk in
            FileHandle.standardOutput.write(Data(chunk.utf8))
        }
        exit(run.status)
    case "help", "-h", "--help":
        print(usage)
    default:
        throw EvalError("unknown command \(command)\n\n\(usage)")
    }
} catch {
    FileHandle.standardError.write(Data("minie-eval: \(error)\n".utf8))
    exit(2)
}
