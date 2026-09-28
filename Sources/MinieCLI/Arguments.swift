import Foundation
import MinieCore

enum OutputFormat: String {
    case text, markdown, json, jsonl
}

struct GlobalOptions {
    var format: OutputFormat = .text
    var profile: ExecutionProfile = .standard
    var offline = false
    var readOnly = false
    var nonInteractive = false
    /// Always use the reason–act agent for natural-language requests.
    var agent = false
}

enum Command {
    case help
    case version
    case request(String)
    case chat
    case summarize(path: String, focus: String?)
    case filesList(path: String, includeHidden: Bool)
    case filesSearch(query: String, root: String, names: Bool, includeHidden: Bool)
    case filesInfo(path: String)
    case textReplace(path: String, find: String, replacement: String)
    case gitStatus
    case review
    case exec(program: String, arguments: [String])
    case doctor
}

struct UsageError: Error, CustomStringConvertible {
    var description: String
}

/// Hand-written parser: immediate, dependency-free, and never touches the runtime (spec §6.1, §17).
enum ArgumentParser {
    static func parse(_ arguments: [String]) throws(UsageError) -> (GlobalOptions, Command) {
        var options = GlobalOptions()
        var positional: [String] = []
        var flags: [String: String] = [:]
        var switches = Set<String>()
        var index = 0
        var passthrough = false
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if passthrough || !argument.hasPrefix("-") || argument == "-" {
                positional.append(argument)
                continue
            }
            switch argument {
            case "--":
                passthrough = true
            case "-h", "--help":
                return (options, .help)
            case "--version":
                return (options, .version)
            case "--offline":
                options.offline = true
            case "--read-only":
                options.readOnly = true
            case "--non-interactive":
                options.nonInteractive = true
            case "--agent":
                options.agent = true
            case "--all", "-a":
                switches.insert("all")
            case "--names":
                switches.insert("names")
            case "--format", "--profile", "--find", "--with", "--focus":
                guard index < arguments.count else { throw UsageError(description: "\(argument) requires a value") }
                let value = arguments[index]
                index += 1
                switch argument {
                case "--format":
                    guard let format = OutputFormat(rawValue: value) else {
                        throw UsageError(description: "--format must be text, markdown, json or jsonl")
                    }
                    options.format = format
                case "--profile":
                    guard let profile = ExecutionProfile(rawValue: value) else {
                        throw UsageError(description: "--profile must be instant, standard or thorough")
                    }
                    options.profile = profile
                default:
                    flags[String(argument.dropFirst(2))] = value
                }
            default:
                throw UsageError(description: "unknown option \(argument)")
            }
        }

        guard let head = positional.first else {
            return (options, .help)
        }
        let rest = Array(positional.dropFirst())
        switch head {
        case "help":
            return (options, .help)
        case "chat":
            return (options, .chat)
        case "doctor":
            return (options, .doctor)
        case "run":
            guard !rest.isEmpty else { throw UsageError(description: "run requires a request") }
            return (options, .request(rest.joined(separator: " ")))
        case "summarize":
            guard rest.count == 1 else { throw UsageError(description: "usage: minie summarize PATH [--focus TEXT]") }
            return (options, .summarize(path: rest[0], focus: flags["focus"]))
        case "files":
            switch rest.first {
            case "list" where rest.count <= 2:
                return (options, .filesList(path: rest.count == 2 ? rest[1] : ".", includeHidden: switches.contains("all")))
            case "search" where rest.count == 2 || rest.count == 3:
                return (options, .filesSearch(query: rest[1], root: rest.count == 3 ? rest[2] : ".", names: switches.contains("names"), includeHidden: switches.contains("all")))
            case "info" where rest.count == 2:
                return (options, .filesInfo(path: rest[1]))
            default:
                throw UsageError(description: "usage: minie files list [PATH] [--all] | files search TEXT [PATH] [--names] [--all] | files info PATH")
            }
        case "text":
            guard rest.first == "replace", rest.count == 2, let find = flags["find"], let replacement = flags["with"] else {
                throw UsageError(description: "usage: minie text replace PATH --find TEXT --with TEXT")
            }
            return (options, .textReplace(path: rest[1], find: find, replacement: replacement))
        case "git":
            guard rest == ["status"] else { throw UsageError(description: "usage: minie git status") }
            return (options, .gitStatus)
        case "review":
            guard rest.isEmpty else { throw UsageError(description: "usage: minie review") }
            return (options, .review)
        case "exec":
            guard passthrough, let program = rest.first else {
                throw UsageError(description: "usage: minie exec -- PROGRAM [ARG...]")
            }
            return (options, .exec(program: program, arguments: Array(rest.dropFirst())))
        case "inspect", "search":
            throw UsageError(description: "'\(head)' is not implemented yet in this build")
        default:
            return (options, .request(positional.joined(separator: " ")))
        }
    }

    static let help = """
    minie — instant, local-first assistant using the on-device Apple model

    USAGE
      minie "request"                     Ask one question and exit (headless: no chat agent). A thinker decides
                                          whether the request needs tools; if so a worker runs them (files, Git,
                                          commands, several reads in parallel) and its report is the answer
                                          (reads outside this folder ask first)
      minie run "request"                 Same as above
      minie chat                          Multi-turn conversation (Ctrl-C cancels the current answer)
      minie summarize PATH [--focus TEXT] Summarize a text file
      minie files list [PATH] [--all]     List a directory (no model)
      minie files search TEXT [PATH] [--names]
                                          Find TEXT in file contents, or in names with --names (no model)
      minie files info PATH               Type, size, dates and permissions (no model)
      minie text replace PATH --find TEXT --with TEXT
                                          Exact replacement with approval and conflict checks (no model)
      minie git status                    Repository status (no model)
      minie review                        Review staged and unstaged changes separately (read-only)
      minie exec -- PROGRAM [ARG...]      Run a program after explicit approval (blocked in --offline/--read-only)
      minie doctor                        Capability and configuration diagnostics

    OPTIONS
      --format text|markdown|json|jsonl   Output format (default text)
      --profile instant|standard|thorough Execution budget (default standard)
      --offline                           Forbid all network access
      --read-only                         Forbid changes to files and external state
      --non-interactive                   Never prompt; unapproved operations fail with exit code 3
      --agent                             Always reason and act with tools (files, Git, system), even for
                                          questions that do not look file-related

    EXIT CODES
      0 completed  2 invalid input  3 permission required/denied  4 capability unavailable
      5 execution failure  6 partial result  7 budget/timeout  130 SIGINT  143 SIGTERM
    """
}

enum ExitCode {
    static let completed: Int32 = 0
    static let invalidInput: Int32 = 2
    static let permission: Int32 = 3
    static let unavailable: Int32 = 4
    static let failure: Int32 = 5
    static let partial: Int32 = 6
    static let budget: Int32 = 7
    static let sigint: Int32 = 130
    static let sigterm: Int32 = 143

    /// Final status first: a useful partial result is 6 regardless of its unmet requirement (spec §6.1).
    static func of(_ result: SessionResult, signal: Int32?) -> Int32 {
        switch result.status {
        case .completed: return completed
        case .partial: return partial
        case .cancelled: return signal == SIGTERM ? sigterm : sigint
        case .failed:
            switch result.failures.first?.code {
            case .invalidInput?, .contextTooLarge?: return invalidInput
            case .permissionRequired?, .permissionDenied?: return permission
            case .modelUnavailable?, .toolUnavailable?, .unsupportedCapability?, .networkUnavailable?: return unavailable
            case .budgetExceeded?, .timeout?: return budget
            default: return failure
            }
        }
    }
}
