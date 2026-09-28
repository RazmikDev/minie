import Darwin
import Foundation

/// Identifies the process that owns a session or a conversation lease (`pid-<n>`), so a later process can tell
/// whether the owner is still alive and recover what it left behind (spec §10.1).
public enum ProcessOwner {
    public static var current: String { id(for: getpid()) }

    static func id(for pid: pid_t) -> String { "pid-\(pid)" }

    /// Owner IDs of this form are checked with `kill(pid, 0)`; unknown formats are assumed alive.
    public static func isAlive(_ owner: String) -> Bool {
        guard owner.hasPrefix("pid-"), let pid = Int32(owner.dropFirst(4)) else { return true }
        return kill(pid, 0) == 0 || errno == EPERM
    }
}
