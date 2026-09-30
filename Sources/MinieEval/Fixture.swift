import Foundation

/// Builds a scenario's folder: files, subfolders and a Git history with fixed authors and dates, so every run
/// starts from the same state.
struct Fixture: Sendable {
    let root: String

    init(_ root: String) {
        self.root = root
    }

    /// A fresh, empty folder at `path`, or under the temporary folder when nil.
    static func create(at path: String? = nil, name: String) throws -> Fixture {
        let base = path ?? NSTemporaryDirectory() + "minie-eval/\(name)-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.removeItem(atPath: base)
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        // The real path (`/private/var/…`), as `minie` reports its sources.
        return Fixture(URL(filePath: base).resolvingSymlinksInPath().path(percentEncoded: false).trimmingSuffix("/"))
    }

    func write(_ path: String, _ text: String) throws {
        let url = URL(filePath: root + "/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func folder(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: root + "/" + path, withIntermediateDirectories: true)
    }

    /// A repository on `main` whose commits are made by one demo author.
    func initRepository() throws {
        try git(["init", "-q", "-b", "main"])
        try git(["config", "user.name", "Alex Demo"])
        try git(["config", "user.email", "alex@example.com"])
        try git(["config", "commit.gpgsign", "false"])
    }

    /// Writes `files`, stages everything and commits it with `message`.
    func commit(_ message: String, _ files: [String: String]) throws {
        for (path, text) in files.sorted(by: { $0.key < $1.key }) { try write(path, text) }
        try git(["add", "-A"])
        try git(["commit", "-q", "-m", message])
    }

    @discardableResult
    func git(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = URL(filePath: root)
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_AUTHOR_DATE"] = "2026-09-28T10:00:00+02:00"
        environment["GIT_COMMITTER_DATE"] = "2026-09-28T10:00:00+02:00"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw EvalError("git \(arguments.joined(separator: " ")) failed: \(text)") }
        return text
    }
}

struct EvalError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) && count > suffix.count ? String(dropLast(suffix.count)) : self
    }
}
