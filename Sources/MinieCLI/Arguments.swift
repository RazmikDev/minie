import Foundation
import MinieCore

enum OutputFormat: String {
    case text, json
}

struct GlobalOptions {
    var format: OutputFormat = .text
    var ollamaModel: String?
    var tree = false
    /// Network access, each site after approval; without it Minie is offline.
    var online = false
    var readOnly = false
    var nonInteractive = false
}

enum Command {
    case help
    case version
    case request(String)
    case chat
    case doctor
    case tools

    /// Which surface the runtime records for this command's sessions.
    var interface: InterfaceKind {
        if case .chat = self { return .chat }
        return .cli
    }
}

struct UsageError: Error, CustomStringConvertible {
    var description: String
}

/// Hand-written parser: immediate, dependency-free, and never touches the runtime (spec §6.1, §17).
enum ArgumentParser {
    static func parse(_ arguments: [String]) throws(UsageError) -> (GlobalOptions, Command) {
        var options = GlobalOptions()
        var positional: [String] = []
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
            case "--online":
                options.online = true
            case "--tree":
                options.tree = true
            case "--read-only":
                options.readOnly = true
            case "--non-interactive":
                options.nonInteractive = true
            case "--model":
                guard index < arguments.count, !arguments[index].hasPrefix("-"),
                      !arguments[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw UsageError(description: "--model requires a local model tag from 'ollama list'")
                }
                options.ollamaModel = arguments[index]
                index += 1
            case "--format":
                guard index < arguments.count else { throw UsageError(description: "--format requires a value") }
                guard let format = OutputFormat(rawValue: arguments[index]) else {
                    throw UsageError(description: "--format must be text or json")
                }
                options.format = format
                index += 1
            default:
                throw UsageError(description: "unknown option \(argument)")
            }
        }

        // No command at all is the interactive chat; anything else is a one-time request, except the two
        // deterministic commands on their own.
        guard let head = positional.first else {
            return (options, .chat)
        }
        switch (head, positional.count) {
        case ("help", 1): return (options, .help)
        case ("doctor", 1): return (options, .doctor)
        case ("tools", 1): return (options, .tools)
        default: return (options, .request(positional.joined(separator: " ")))
        }
    }

    static let help = """
    minie — instant, local-first assistant using Apple Intelligence or local Ollama

    USAGE
      minie                               Interactive chat: a multi-turn conversation that shows how much of the
                                          model's context it takes (Ctrl-C cancels the current answer)
      minie "request"                     One-time request: answer or do it, then exit. A thinker decides whether
                                          it needs tools; if so a worker runs them (files, Git, commands, the web)
                                          and its report is the answer. Piped stdin is attached as data
      minie tools                         Minie's tools and how each runs with these options: at once, after
                                          approval, or blocked and why (no model; the model's list_tools)
      minie doctor                        Capability and configuration diagnostics

    OPTIONS
      --format text|json                  Output format (default text); json is one final result object
      --model TAG                         Use an installed Ollama model (default: Apple on-device model)
      --tree                              Show live routing, tools and timings on a text terminal
      --online                            Allow network access, each site after approval (default: offline)
      --read-only                         Forbid changes to files and external state
      --non-interactive                   Never prompt; unapproved operations fail with exit code 3

    EXIT CODES
      0 completed  2 invalid input  3 permission required/denied  4 capability unavailable
      5 failed or incomplete  130 SIGINT  143 SIGTERM
    """
}
