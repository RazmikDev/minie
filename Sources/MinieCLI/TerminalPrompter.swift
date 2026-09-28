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
        var text = "\n" + Style.bold("Minie wants to run \(request.toolName)") + "\n"
        text += "  \(request.normalizedArguments)\n"
        if let preview = request.preview, !preview.isEmpty {
            // The user approves the exact text that will be written, not a one-line excerpt of it.
            text += Style.dim("  ┌ content") + "\n"
            text += preview.split(separator: "\n", omittingEmptySubsequences: false).map { "  │ \($0)" }.joined(separator: "\n") + "\n"
            text += Style.dim("  └") + "\n"
        }
        text += Style.dim("  effects: \(effects)") + "\n"
        if request.effects.isUnknown {
            text += Style.yellow("  This runs a script or another command; what it does cannot be checked in advance.") + "\n"
        } else if request.effects.effects.contains(.privilegedExecution) {
            text += Style.yellow("  The program's effects are not confined to the working directory.") + "\n"
        }
        let folders = PermissionGrant.readScope(request)
        let scope = folders.map { " (reads in \($0.joined(separator: ", ")))" }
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

/// Reads a line from stdin on a dedicated thread.
func readInputLine() async -> String? {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread {
            continuation.resume(returning: readLine(strippingNewline: true))
        }
    }
}

/// Reads bounded piped stdin as input data (never as permission responses).
///
/// Only pipes (`cmd | minie …`) and redirected files (`minie … < file`) are read. Sockets and other inherited
/// descriptors are ignored: launchers and IDEs often hand children a stdin that never reaches EOF.
func readPipedStdin(limit: Int = 1 << 20) -> (text: String, truncated: Bool)? {
    var info = stat()
    guard fstat(STDIN_FILENO, &info) == 0 else { return nil }
    let type = info.st_mode & S_IFMT
    guard type == S_IFIFO || type == S_IFREG else { return nil }
    let data = FileHandle.standardInput.readData(ofLength: limit + 1)
    guard !data.isEmpty else { return nil }
    return (String(decoding: data.prefix(limit), as: UTF8.self), data.count > limit)
}
