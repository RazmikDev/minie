import Darwin
import Foundation
import MinieCore

/// Asks for approval on the controlling terminal. Never reads decisions from piped stdin (spec §6.1).
struct TerminalPrompter: PermissionPrompter {
    /// Whether a controlling terminal can be opened.
    static var isAvailable: Bool {
        let fd = open("/dev/tty", O_RDWR | O_NOCTTY)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    func decide(_ request: PermissionRequest) async -> PermissionDecision {
        let effects = request.effects.effects.names.joined(separator: ", ")
        var text = "\n" + Style.bold(Self.headline(request.toolName)) + "\n"
        text += "  \(request.normalizedArguments)\n"
        if let preview = request.preview, !preview.isEmpty {
            // The user approves the exact text that will be written, not a one-line excerpt of it.
            text += Style.dim("  ┌ content") + "\n"
            text += preview.split(separator: "\n", omittingEmptySubsequences: false).map { "  │ \($0)" }.joined(separator: "\n") + "\n"
            text += Style.dim("  └") + "\n"
        }
        // Why it asks, from the command classifier or the tool: "deletes a.txt", "contacts example.com".
        for reason in request.effects.reasons {
            text += Style.yellow("  • \(reason)") + "\n"
        }
        text += Style.dim("  effects: \(effects)") + "\n"
        if request.effects.reasons.isEmpty {
            if request.effects.isUnknown {
                text += Style.yellow("  This runs a script or another command; what it does cannot be checked in advance.") + "\n"
            } else if request.effects.effects.contains(.privilegedExecution) {
                text += Style.yellow("  The program's effects are not confined to the working directory.") + "\n"
            }
        }
        let scope = PermissionGrant.readScope(request).map { " (reads in \($0.joined(separator: ", ")))" }
            ?? PermissionGrant.hostScope(request).map { " (pages on \($0.joined(separator: ", ")))" }
            ?? (request.effects.effects.contains(.privilegedExecution) ? " (this exact command)" : "")
        let choices = request.allowedLifetimes.map { lifetime -> String in
            switch lifetime {
            case .once: "[y] once"
            case .session: "[s] this session\(scope)"
            case .persistent: "[a] always\(scope)"
            }
        }
        text += "  Allow? \(choices.joined(separator: "  "))  [N] no: "
        guard let answer = await Self.ask(text) else { return .deny }
        switch answer.lowercased() {
        case "y" where request.allowedLifetimes.contains(.once), "yes" where request.allowedLifetimes.contains(.once): return .allow(.once)
        case "s" where request.allowedLifetimes.contains(.session): return .allow(.session)
        case "a" where request.allowedLifetimes.contains(.persistent): return .allow(.persistent)
        default: return .deny
        }
    }

    static func headline(_ toolName: String) -> String {
        switch toolName {
        case "exec", "shell": "Minie wants to run a command"
        case "web.fetch": "Minie wants to read a web page"
        case "web.browser": "Minie wants to open a web page in Safari"
        default: "Minie wants to run \(toolName)"
        }
    }

    /// Reads one line from /dev/tty on a dedicated thread so the cooperative pool is never blocked.
    static func ask(_ prompt: String) async -> String? {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                guard let tty = fopen("/dev/tty", "r+") else {
                    continuation.resume(returning: nil)
                    return
                }
                defer { fclose(tty) }
                fputs(prompt, tty)
                fflush(tty)
                var line: UnsafeMutablePointer<CChar>?
                var capacity = 0
                defer { free(line) }
                guard getline(&line, &capacity, tty) > 0, let line else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: String(cString: line).trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }
}
