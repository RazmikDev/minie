import Foundation
import MinieCore

/// The OS-enforced runner for commands (spec §19): `sandbox-exec` with one of two profiles. A command classified
/// read-only runs with every network operation and every file write denied, except writes to the per-user temporary
/// folder and `/dev/null`: the classifier decides a command only reads; the kernel makes sure of it, so a flag the
/// rules missed fails instead of writing. An approved command in offline mode runs with only the network denied, so it
/// may change files but never reach the internet. Reads are not confined; the permission engine governs which paths
/// a command may name.
///
/// `sandbox-exec` is deprecated by Apple but ships with macOS 27 (verified in `CommandSandboxTests`). Without it,
/// nothing is classified read-only and every command asks.
public enum CommandSandbox {
    public static let executable = "/usr/bin/sandbox-exec"

    public enum Confinement: Sendable {
        /// No network and no writes outside the temporary folder.
        case readOnly
        /// No network; writes are allowed.
        case offline
    }

    public static var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: executable) }

    static func profile(_ confinement: Confinement) -> String {
        switch confinement {
        case .readOnly: readOnlyProfile()
        case .offline: "(version 1)\n(allow default)\n(deny network*)"
        }
    }

    /// The read-only profile, with the temporary folder under both its link and its real path (`/var` → `/private/var`).
    static func readOnlyProfile(temporaryDirectory: String = NSTemporaryDirectory()) -> String {
        let temporary = CanonicalPath.standardized(temporaryDirectory)
        // Foundation's symlink resolution drops `/private`; the kernel matches the real path.
        let real = realpath(temporary, nil).map { pointer in defer { free(pointer) }; return String(cString: pointer) } ?? temporary
        let folders = Set([temporary, real]).sorted().map { "(subpath \(quoted($0)))" }.joined(separator: " ")
        return """
        (version 1)
        (allow default)
        (deny network*)
        (deny file-write*)
        (allow file-write* (literal "/dev/null") (literal "/dev/zero") (literal "/dev/dtracehelper") \(folders))
        """
    }

    /// `spec` run inside the sandbox: same program, arguments, folder and environment.
    public static func wrap(_ spec: ProcessSpec, _ confinement: Confinement) -> ProcessSpec {
        var wrapped = spec
        wrapped.executable = executable
        wrapped.arguments = ["-p", profile(confinement), spec.executable] + spec.arguments
        return wrapped
    }

    private static func quoted(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
