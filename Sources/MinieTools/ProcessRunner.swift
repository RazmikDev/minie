import Darwin
import Foundation
import MinieCore
import Synchronization

/// A fully resolved process invocation: absolute executable plus argument array, never a shell string (spec §15.3).
public struct ProcessSpec: Codable, Sendable, Hashable {
    public var executable: String
    public var arguments: [String]
    public var workingDirectory: String
    /// Complete environment of the child. Build it with `ProcessEnvironment.minimal(adding:)`.
    public var environment: [String: String]
    /// Bytes retained per stream; the rest is counted and discarded.
    public var captureLimit: Int

    public init(executable: String, arguments: [String], workingDirectory: String, environment: [String: String], captureLimit: Int = 1 << 20) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.captureLimit = captureLimit
    }
}

public struct ProcessOutput: Codable, Sendable, Hashable {
    public var exitStatus: Int32?
    public var terminatingSignal: Int32?
    public var stdout: String
    public var stderr: String
    public var stdoutBytes: Int
    public var stderrBytes: Int
    /// Processes of the child's group still alive after it exited (they escaped normal completion).
    public var lingeringDescendants: Bool

    public var stdoutTruncated: Bool { stdoutBytes > stdout.utf8.count }
    public var stderrTruncated: Bool { stderrBytes > stderr.utf8.count }
    public var succeeded: Bool { exitStatus == 0 }
}

public enum ProcessEnvironment {
    /// A minimal documented environment; unrelated variables (tokens, credentials) are not inherited (spec §15.3).
    public static let inheritedKeys = ["PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "TERM", "SHELL", "DEVELOPER_DIR"]

    public static func minimal(adding overrides: [String: String] = [:]) -> [String: String] {
        let current = ProcessInfo.processInfo.environment
        var environment: [String: String] = [:]
        for key in inheritedKeys { environment[key] = current[key] }
        environment["PATH"] = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return environment.merging(overrides) { _, new in new }
    }

    /// Resolves a bare program name against PATH, and a path ("./build.sh") against `directory`. Returns nil if
    /// not found or not executable.
    public static func resolve(_ program: String, path: String? = nil, relativeTo directory: String = FileManager.default.currentDirectoryPath) -> String? {
        if program.contains("/") {
            let absolute = CanonicalPath.resolved(program, relativeTo: directory)
            return FileManager.default.isExecutableFile(atPath: absolute) ? absolute : nil
        }
        let search = path ?? ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        for directory in search.split(separator: ":") {
            let candidate = "\(directory)/\(program)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}

/// Spawns a child in its own process group, streams bounded output, and on cancellation sends SIGTERM to the
/// group, waits a grace period, then SIGKILL. Never signals processes outside the group it created (spec §11.3).
public enum ProcessRunner {
    public static let terminationGrace: Duration = .seconds(2)

    public static func run(
        _ spec: ProcessSpec,
        onOutput: @escaping @Sendable (_ stream: ProcessStream, _ text: String) async -> Void = { _, _ in }
    ) async throws -> ProcessOutput {
        let stdoutPipe = try Pipe()
        let stderrPipe = try Pipe()
        let pid = try spawn(spec, stdout: stdoutPipe.write, stderr: stderrPipe.write)
        close(stdoutPipe.write)
        close(stderrPipe.write)

        let exited = Flag()
        let (events, continuation) = AsyncStream<(ProcessStream, String)>.makeStream(bufferingPolicy: .bufferingNewest(256))
        let stdoutCapture = Capture(limit: spec.captureLimit)
        let stderrCapture = Capture(limit: spec.captureLimit)
        let readers = DispatchGroup()
        for (fd, capture, stream) in [(stdoutPipe.read, stdoutCapture, ProcessStream.stdout), (stderrPipe.read, stderrCapture, .stderr)] {
            readers.enter()
            Thread.detachNewThread {
                defer { close(fd); readers.leave() }
                var buffer = [UInt8](repeating: 0, count: 16 << 10)
                while true {
                    let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { break }
                    let chunk = Array(buffer[0 ..< count])
                    capture.append(chunk)
                    continuation.yield((stream, String(decoding: chunk, as: UTF8.self)))
                }
            }
        }
        let forwarder = Task {
            for await (stream, text) in events { await onOutput(stream, text) }
        }

        let status: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { (resume: CheckedContinuation<Int32, Never>) in
                Thread.detachNewThread {
                    var status: Int32 = 0
                    while waitpid(pid, &status, 0) < 0, errno == EINTR {}
                    exited.set()
                    resume.resume(returning: status)
                }
            }
        } onCancel: {
            terminate(group: pid, unless: exited)
        }

        let lingering = killpg(pid, 0) == 0
        if Task.isCancelled, lingering { terminate(group: pid) }
        // Wait for pipes to drain; descendants holding the pipes open are bounded by the grace period.
        _ = await withCheckedContinuation { (resume: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async {
                let result = readers.wait(timeout: .now() + .seconds(2))
                resume.resume(returning: result == .success)
            }
        }
        continuation.finish()
        await forwarder.value
        try Task.checkCancellation()

        let exitCode: Int32? = (status & 0x7F) == 0 ? (status >> 8) & 0xFF : nil
        let signal: Int32? = (status & 0x7F) != 0 && (status & 0x7F) != 0x7F ? status & 0x7F : nil
        return ProcessOutput(
            exitStatus: exitCode,
            terminatingSignal: signal,
            stdout: stdoutCapture.text,
            stderr: stderrCapture.text,
            stdoutBytes: stdoutCapture.total,
            stderrBytes: stderrCapture.total,
            lingeringDescendants: lingering
        )
    }

    static func spawn(_ spec: ProcessSpec, stdout: Int32, stderr: Int32) throws -> pid_t {
        var actions = posix_spawn_file_actions_t(nil as OpaquePointer?)
        var attributes = posix_spawnattr_t(nil as OpaquePointer?)
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO)
        posix_spawn_file_actions_addchdir(&actions, spec.workingDirectory)
        // Own process group (pgid = child pid); close every other descriptor in the child.
        posix_spawnattr_setpgroup(&attributes, 0)
        // Reset signal dispositions and the blocked mask: worker threads block signals, and a child inheriting
        // that mask would ignore SIGTERM and only die at the SIGKILL after the grace period.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var defaults = sigset_t()
        sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        posix_spawnattr_setsigmask(&attributes, &unblocked)

        let argv = ([spec.executable] + spec.arguments).map { strdup($0) } + [nil]
        let envp = spec.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, spec.executable, &actions, &attributes, argv, envp)
        guard result == 0 else {
            throw TaskFailure(.toolExecutionFailed, "Could not start \(spec.executable): \(String(cString: strerror(result)))")
        }
        return pid
    }

    /// SIGTERM to the owned group, then SIGKILL after the grace period if the child has not exited or anything in
    /// its group is still alive. Skipped when `exited` is already set (the child finished before the cancellation
    /// arrived); without a flag, only a group that is still alive is killed.
    static func terminate(group pid: pid_t, unless exited: Flag? = nil) {
        guard exited?.value != true else { return }
        killpg(pid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(Int(terminationGrace.components.seconds))) {
            if exited?.value == false || killpg(pid, 0) == 0 { killpg(pid, SIGKILL) }
        }
    }

    struct Pipe {
        let read: Int32
        let write: Int32

        init() throws {
            var fds: [Int32] = [0, 0]
            guard pipe(&fds) == 0 else { throw TaskFailure(.toolExecutionFailed, "Could not create a pipe.") }
            read = fds[0]
            write = fds[1]
            // Parent ends must not leak into other children.
            _ = fcntl(read, F_SETFD, FD_CLOEXEC)
            _ = fcntl(write, F_SETFD, FD_CLOEXEC)
        }
    }

    final class Flag: Sendable {
        private let state = Mutex(false)
        func set() { state.withLock { $0 = true } }
        var value: Bool { state.withLock { $0 } }
    }

    final class Capture: Sendable {
        private let state: Mutex<(bytes: [UInt8], total: Int)>
        let limit: Int

        init(limit: Int) {
            self.limit = limit
            state = Mutex(([], 0))
        }

        func append(_ chunk: [UInt8]) {
            state.withLock { state in
                state.total += chunk.count
                let room = limit - state.bytes.count
                if room > 0 { state.bytes.append(contentsOf: chunk.prefix(room)) }
            }
        }

        var text: String { state.withLock { String(decoding: $0.bytes, as: UTF8.self) } }
        var total: Int { state.withLock { $0.total } }
    }
}
