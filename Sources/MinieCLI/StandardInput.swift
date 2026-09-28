import Darwin
import Foundation

/// Reads a line from stdin on a dedicated thread so the cooperative pool is never blocked.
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
