import Darwin
import Foundation
import Synchronization

/// Writes to a file descriptor, detecting a closed pipe (EPIPE) instead of dying on SIGPIPE.
final class OutputStream: Sendable {
    let descriptor: Int32
    private let closed = Mutex(false)

    init(_ descriptor: Int32) {
        self.descriptor = descriptor
    }

    var isTerminal: Bool { isatty(descriptor) == 1 }
    var isClosed: Bool { closed.withLock { $0 } }

    /// Returns false once the reader has gone away.
    @discardableResult
    func write(_ string: String) -> Bool {
        if isClosed { return false }
        var bytes = Array(string.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeMutableBytes { Darwin.write(descriptor, $0.baseAddress! + offset, $0.count - offset) }
            if written < 0 {
                if errno == EINTR { continue }
                closed.withLock { $0 = true }
                return false
            }
            offset += written
        }
        return true
    }
}

let standardOutput = OutputStream(STDOUT_FILENO)
let standardError = OutputStream(STDERR_FILENO)

/// ANSI styling, applied only when stderr is a terminal and `NO_COLOR` is unset.
enum Style {
    static let enabled = standardError.isTerminal && ProcessInfo.processInfo.environment["NO_COLOR"] == nil

    private static func wrap(_ text: String, _ on: String, _ off: String = "0") -> String {
        enabled ? "\u{1B}[\(on)m\(text)\u{1B}[\(off)m" : text
    }

    static func dim(_ text: String) -> String { wrap(text, "2") }
    static func bold(_ text: String) -> String { wrap(text, "1") }
    static func yellow(_ text: String) -> String { wrap(text, "33") }
    static func red(_ text: String) -> String { wrap(text, "31") }
    static func cyan(_ text: String) -> String { wrap(text, "36") }
    static func blue(_ text: String) -> String { wrap(text, "34") }
    /// Only for what really happened: an approval given, a change applied.
    static func green(_ text: String) -> String { wrap(text, "32") }
    static func magenta(_ text: String) -> String { wrap(text, "35") }
    static func badge(_ text: String) -> String { wrap(" " + text + " ", "1;7;36") }
    static func selection(_ text: String) -> String { wrap(" " + text + " ", "1;7;35") }
    static func italic(_ text: String) -> String { wrap(text, "3", "23") }
}

enum Terminal {
    /// Width of the controlling terminal, from the tty, else `COLUMNS`, else 80.
    static func columns() -> Int {
        var size = winsize()
        if ioctl(STDERR_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0 { return Int(size.ws_col) }
        if let env = ProcessInfo.processInfo.environment["COLUMNS"], let columns = Int(env), columns > 0 { return columns }
        return 80
    }
}
