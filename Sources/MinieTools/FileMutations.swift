import Darwin
import Foundation
import MinieCore

/// Resolves a path that may not exist yet: the existing parent folder is canonicalized (symlinks resolved), so a
/// link cannot redirect a write outside the approved location; the final component is kept as given.
public enum NewPath {
    public static func canonical(_ path: String, relativeTo base: String = FileManager.default.currentDirectoryPath) throws -> String {
        let standardized = CanonicalPath.standardized(CanonicalPath.absolute(path, relativeTo: base))
        let name = (standardized as NSString).lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != ".." else {
            throw TaskFailure(.invalidInput, "\(path) is not a valid file or folder name.")
        }
        let parent = CanonicalPath.resolved((standardized as NSString).deletingLastPathComponent)
        return (parent as NSString).appendingPathComponent(name)
    }

    static func requireParentFolder(_ path: String) throws {
        var isDirectory: ObjCBool = false
        let parent = (path as NSString).deletingLastPathComponent
        guard FileManager.default.fileExists(atPath: parent, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw TaskFailure(.invalidInput, "The folder \(parent) does not exist; create it first.")
        }
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }
}

// MARK: - Create file

/// Creates a new text file. Never overwrites: an existing path is a conflict (edit existing files with text.replace).
public struct CreateFileTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var path: String
        public var content: String
        public init(path: String, content: String) {
            self.path = path
            self.content = content
        }
    }

    public struct Output: Codable, Sendable {
        public var path: String
        public var bytes: Int
        public var digest: String
    }

    public static let maxBytes = 1 << 20

    public let descriptor = ToolDescriptor(
        name: "files.create",
        purpose: "Create a new text file.",
        capability: .files,
        maximumRisk: .localMutation,
        retrySafety: .requiresReconciliation,
        reversible: true,
        timeout: .seconds(10)
    )

    public init() {}

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        guard arguments.content.utf8.count <= Self.maxBytes else { throw TaskFailure(.invalidInput, "The file content is larger than 1 MiB.") }
        return ToolEffects(effects: .localMutation, paths: [try NewPath.canonical(arguments.path)])
    }

    public func describe(_ arguments: Arguments) -> String {
        let path = (try? NewPath.canonical(arguments.path)) ?? arguments.path
        let lines = arguments.content.split(separator: "\n", omittingEmptySubsequences: false).count
        let preview = arguments.content.prefix(120).replacingOccurrences(of: "\n", with: "⏎")
        return "\(path) (\(arguments.content.utf8.count) bytes, \(lines) line\(lines == 1 ? "" : "s")): \(preview.debugDescription)\(arguments.content.count > 120 ? "…" : "")"
    }

    public static let previewLines = 40

    /// The text being approved: the whole file, or its first lines with a note on how much is left.
    public func preview(_ arguments: Arguments) -> String? {
        let lines = arguments.content.split(separator: "\n", omittingEmptySubsequences: false)
        let shown = lines.prefix(Self.previewLines).joined(separator: "\n")
        let more = lines.count - min(lines.count, Self.previewLines)
        return more > 0 ? shown + "\n… \(more) more line\(more == 1 ? "" : "s")" : shown
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let path = try NewPath.canonical(arguments.path)
        try NewPath.requireParentFolder(path)
        let data = Data(arguments.content.utf8)
        // O_EXCL makes "create, never overwrite" atomic with respect to other writers.
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o644)
        guard fd >= 0 else {
            if errno == EEXIST { throw TaskFailure(.conflict, "\(path) already exists; nothing was written.", details: ["path": path]) }
            throw TaskFailure(.toolExecutionFailed, "Cannot create \(path): \(String(cString: strerror(errno)))")
        }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        fsync(fd)
        close(fd)
        guard written == data.count, (try? Data(contentsOf: URL(filePath: path))) == data else {
            throw TaskFailure(.effectUnknown, "\(path) was created but its content could not be verified.", details: ["path": path])
        }
        let digest = ContentDigest.sha256(data)
        return ToolOutcome(
            Output(path: path, bytes: data.count, digest: digest),
            sources: [SourceReference(kind: .file, identity: path, retrievedAt: Date(), revision: digest)],
            effects: [EffectRecord(summary: "Created \(path)", effects: .localMutation, outcome: .applied, taskID: context.taskID, toolName: descriptor.name, paths: [path])]
        )
    }
}

// MARK: - Create folder

public struct CreateFolderTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var path: String
        public init(path: String) { self.path = path }
    }

    public struct Output: Codable, Sendable {
        public var path: String
        public var created: Bool
    }

    public let descriptor = ToolDescriptor(
        name: "files.mkdir",
        purpose: "Create a folder, including missing parent folders.",
        capability: .files,
        maximumRisk: .localMutation,
        retrySafety: .idempotent,
        reversible: true,
        timeout: .seconds(10)
    )

    public init() {}

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        ToolEffects(effects: .localMutation, paths: [CanonicalPath.resolved(arguments.path)])
    }

    public func describe(_ arguments: Arguments) -> String {
        CanonicalPath.resolved(arguments.path)
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let path = CanonicalPath.resolved(arguments.path)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw TaskFailure(.conflict, "\(path) exists and is not a folder.") }
            return ToolOutcome(Output(path: path, created: false))
        }
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        } catch {
            throw TaskFailure(.toolExecutionFailed, "Cannot create \(path): \(error.localizedDescription)")
        }
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw TaskFailure(.effectUnknown, "\(path) could not be verified after creation.")
        }
        return ToolOutcome(
            Output(path: path, created: true),
            sources: [SourceReference(kind: .file, identity: path, retrievedAt: Date())],
            effects: [EffectRecord(summary: "Created folder \(path)", effects: .localMutation, outcome: .applied, taskID: context.taskID, toolName: descriptor.name, paths: [path])]
        )
    }
}

// MARK: - Move and copy

/// Moves/renames or copies a file or folder. Never overwrites: an existing destination is a conflict.
public struct TransferItemTool: MinieTool {
    public enum Mode: String, Codable, Sendable { case move, copy }

    public struct Arguments: Codable, Sendable {
        public var mode: Mode
        public var source: String
        public var destination: String
        public init(_ mode: Mode, source: String, destination: String) {
            self.mode = mode
            self.source = source
            self.destination = destination
        }
    }

    public struct Output: Codable, Sendable {
        public var mode: Mode
        public var source: String
        public var destination: String
    }

    public let descriptor = ToolDescriptor(
        name: "files.transfer",
        purpose: "Move, rename or copy a file or folder without overwriting.",
        capability: .files,
        maximumRisk: .localMutation,
        retrySafety: .requiresReconciliation,
        reversible: true,
        timeout: .seconds(60)
    )

    public init() {}

    /// A destination naming an existing folder means "into that folder", like `mv`/`cp`.
    static func resolvedDestination(_ arguments: Arguments, source: String) throws -> String {
        var isDirectory: ObjCBool = false
        let direct = try NewPath.canonical(arguments.destination)
        if FileManager.default.fileExists(atPath: direct, isDirectory: &isDirectory), isDirectory.boolValue, direct != source {
            return (direct as NSString).appendingPathComponent((source as NSString).lastPathComponent)
        }
        return direct
    }

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        // The source itself is not followed if it is a symlink: the link is moved/copied, not its target.
        let source = try NewPath.canonical(arguments.source)
        guard NewPath.exists(source) else { throw TaskFailure(.invalidInput, "\(arguments.source) does not exist.") }
        let destination = try Self.resolvedDestination(arguments, source: source)
        let effects: EffectSet = arguments.mode == .move ? .localMutation : [.localRead, .localMutation]
        return ToolEffects(effects: effects, paths: [source, destination])
    }

    public func describe(_ arguments: Arguments) -> String {
        let source = (try? NewPath.canonical(arguments.source)) ?? arguments.source
        let destination = (try? Self.resolvedDestination(arguments, source: source)) ?? arguments.destination
        return "\(arguments.mode.rawValue) \(source) → \(destination)"
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let source = try NewPath.canonical(arguments.source)
        let destination = try Self.resolvedDestination(arguments, source: source)
        guard NewPath.exists(source) else { throw TaskFailure(.conflict, "\(source) no longer exists; nothing was changed.") }
        guard !NewPath.exists(destination) else {
            throw TaskFailure(.conflict, "\(destination) already exists; nothing was changed.", details: ["path": destination])
        }
        guard !(destination + "/").hasPrefix(source + "/") else {
            throw TaskFailure(.invalidInput, "Cannot \(arguments.mode.rawValue) a folder into itself.")
        }
        try NewPath.requireParentFolder(destination)
        do {
            switch arguments.mode {
            case .move: try FileManager.default.moveItem(atPath: source, toPath: destination)
            case .copy: try FileManager.default.copyItem(atPath: source, toPath: destination)
            }
        } catch {
            throw TaskFailure(.toolExecutionFailed, "\(arguments.mode.rawValue.capitalized) failed: \(error.localizedDescription)")
        }
        let verified = NewPath.exists(destination) && (arguments.mode == .copy || !NewPath.exists(source))
        guard verified else {
            throw TaskFailure(.effectUnknown, "The \(arguments.mode.rawValue) of \(source) could not be verified.")
        }
        let verb = arguments.mode == .move ? "Moved" : "Copied"
        return ToolOutcome(
            Output(mode: arguments.mode, source: source, destination: destination),
            sources: [SourceReference(kind: .file, identity: destination, retrievedAt: Date())],
            effects: [EffectRecord(summary: "\(verb) \(source) → \(destination)", effects: .localMutation, outcome: .applied, taskID: context.taskID, toolName: descriptor.name, paths: [source, destination])]
        )
    }
}

// MARK: - Exact text replacement

/// Deterministic exact replacement following the mutation protocol (spec §18.4): the caller supplies the preimage
/// digest it read; the tool rechecks it immediately before an atomic write and verifies the result.
public struct ReplaceTextTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var path: String
        public var find: String
        public var replacement: String
        /// Digest of the snapshot the change was prepared against.
        public var expectedDigest: String

        public init(path: String, find: String, replacement: String, expectedDigest: String) {
            self.path = path
            self.find = find
            self.replacement = replacement
            self.expectedDigest = expectedDigest
        }
    }

    public struct Output: Codable, Sendable {
        public var path: String
        public var replacements: Int
        public var previousDigest: String
        public var newDigest: String
    }

    public let descriptor = ToolDescriptor(
        name: "text.replace",
        purpose: "Replace exact text in one file.",
        capability: .text,
        maximumRisk: .localMutation,
        retrySafety: .requiresReconciliation,
        reversible: true,
        timeout: .seconds(10)
    )

    public init() {}

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        guard !arguments.find.isEmpty else { throw TaskFailure(.invalidInput, "--find must not be empty.") }
        return ToolEffects(effects: [.localRead, .localMutation], paths: [CanonicalPath.resolved(arguments.path)])
    }

    public func describe(_ arguments: Arguments) -> String {
        "\(CanonicalPath.resolved(arguments.path)): replace \(arguments.find.debugDescription) with \(arguments.replacement.debugDescription)"
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let path = CanonicalPath.resolved(arguments.path)
        let url = URL(filePath: path)
        let current = try Data(contentsOf: url)
        let currentDigest = ContentDigest.sha256(current)
        guard currentDigest == arguments.expectedDigest else {
            throw TaskFailure(
                .conflict,
                "\(path) changed after the edit was prepared; nothing was written.",
                details: ["path": path, "expected": arguments.expectedDigest, "actual": currentDigest]
            )
        }
        guard let (text, encoding) = TextFile.decode(current), encoding == "utf-8" else {
            throw TaskFailure(.unsupportedCapability, "Only UTF-8 files can be edited.")
        }
        let occurrences = text.components(separatedBy: arguments.find).count - 1
        guard occurrences > 0 else {
            throw TaskFailure(.invalidInput, "The text to find does not occur in \(path).")
        }
        let updated = Data(text.replacingOccurrences(of: arguments.find, with: arguments.replacement).utf8)
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        do {
            try updated.write(to: url, options: .atomic)
        } catch {
            throw TaskFailure(.toolExecutionFailed, "Writing \(path) failed: \(error.localizedDescription)")
        }
        if let permissions = attributes?[.posixPermissions] {
            try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
        }
        // Verify the postcondition rather than trusting the write call.
        let written = try Data(contentsOf: url)
        let newDigest = ContentDigest.sha256(written)
        guard written == updated else {
            throw TaskFailure(.effectUnknown, "\(path) does not contain the expected content after writing.")
        }
        return ToolOutcome(
            Output(path: path, replacements: occurrences, previousDigest: currentDigest, newDigest: newDigest),
            sources: [SourceReference(kind: .file, identity: path, retrievedAt: Date(), revision: newDigest)],
            effects: [EffectRecord(
                summary: "Replaced \(occurrences) occurrence(s) in \(path)",
                effects: .localMutation,
                outcome: .applied,
                taskID: context.taskID,
                toolName: descriptor.name,
                paths: [path]
            )]
        )
    }
}

// MARK: - Append text

/// Adds text at the end of an existing UTF-8 file. Same protocol as `ReplaceTextTool`: prepared against a
/// snapshot digest, applied only if the file is unchanged when the user approves, verified after writing. A
/// newline separates the addition from a last line that lacks one.
public struct AppendTextTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var path: String
        public var text: String
        /// Digest of the snapshot the change was prepared against.
        public var expectedDigest: String

        public init(path: String, text: String, expectedDigest: String) {
            self.path = path
            self.text = text
            self.expectedDigest = expectedDigest
        }
    }

    public struct Output: Codable, Sendable {
        public var path: String
        public var appendedBytes: Int
        public var newDigest: String
    }

    public let descriptor = ToolDescriptor(
        name: "text.append",
        purpose: "Add text at the end of one file.",
        capability: .text,
        maximumRisk: .localMutation,
        retrySafety: .requiresReconciliation,
        reversible: true,
        timeout: .seconds(10)
    )

    public init() {}

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        guard !arguments.text.isEmpty else { throw TaskFailure(.invalidInput, "There is no text to add.") }
        return ToolEffects(effects: [.localRead, .localMutation], paths: [CanonicalPath.resolved(arguments.path)])
    }

    public func describe(_ arguments: Arguments) -> String {
        "\(CanonicalPath.resolved(arguments.path)): add \(arguments.text.utf8.count) bytes at the end"
    }

    /// The user approves the exact text that will be added.
    public func preview(_ arguments: Arguments) -> String? {
        arguments.text
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let path = CanonicalPath.resolved(arguments.path)
        let url = URL(filePath: path)
        let current = try Data(contentsOf: url)
        let currentDigest = ContentDigest.sha256(current)
        guard currentDigest == arguments.expectedDigest else {
            throw TaskFailure(.conflict, "\(path) changed after the addition was prepared; nothing was written.",
                              details: ["path": path, "expected": arguments.expectedDigest, "actual": currentDigest])
        }
        guard let (text, encoding) = TextFile.decode(current), encoding == "utf-8" else {
            throw TaskFailure(.unsupportedCapability, "Only UTF-8 files can be edited.")
        }
        let separator = text.isEmpty || text.hasSuffix("\n") ? "" : "\n"
        let addition = separator + arguments.text + (arguments.text.hasSuffix("\n") ? "" : "\n")
        let updated = Data((text + addition).utf8)
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        do {
            try updated.write(to: url, options: .atomic)
        } catch {
            throw TaskFailure(.toolExecutionFailed, "Writing \(path) failed: \(error.localizedDescription)")
        }
        if let permissions = attributes?[.posixPermissions] {
            try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
        }
        let written = try Data(contentsOf: url)
        guard written == updated else {
            throw TaskFailure(.effectUnknown, "\(path) does not contain the expected content after writing.")
        }
        let newDigest = ContentDigest.sha256(written)
        return ToolOutcome(
            Output(path: path, appendedBytes: addition.utf8.count, newDigest: newDigest),
            sources: [SourceReference(kind: .file, identity: path, retrievedAt: Date(), revision: newDigest)],
            effects: [EffectRecord(summary: "Added \(addition.utf8.count) bytes at the end of \(path)", effects: .localMutation, outcome: .applied,
                                   taskID: context.taskID, toolName: descriptor.name, paths: [path])]
        )
    }
}
