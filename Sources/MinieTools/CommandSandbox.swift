import Foundation
import MinieCore

/// The OS-enforced runner for commands classified read-only (spec §19): `sandbox-exec` with a profile that denies
/// every network operation and every file write except to the per-user temporary folder and `/dev/null`. The
/// classifier decides a command only reads; the kernel makes sure of it, so a flag the rules missed fails instead
/// of writing. Reads are not confined; the permission engine governs which paths a command may name.
///
/// `sandbox-exec` is deprecated by Apple but ships with macOS 27 (verified in `CommandSandboxTests`). Without it,
/// nothing is classified read-only and every command asks.
public enum CommandSandbox {
    public static let executable = "/usr/bin/sandbox-exec"

    public static var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: executable) }

    /// The profile, with the temporary folder under both its link and its real path (`/var` → `/private/var`).
    static func profile(temporaryDirectory: String = NSTemporaryDirectory()) -> String {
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
    public static func wrap(_ spec: ProcessSpec) -> ProcessSpec {
        var wrapped = spec
        wrapped.executable = executable
        wrapped.arguments = ["-p", profile(), spec.executable] + spec.arguments
        return wrapped
    }

    private static func quoted(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
