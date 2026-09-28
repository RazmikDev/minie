import Foundation
import MinieCore

/// Path handling shared by file tools. Scope is checked on canonical, symlink-resolved paths (spec §15.1).
public enum FileSystemPaths {
    /// Absolute, standardized, symlink-resolved path. Relative paths resolve against `base`.
    public static func canonical(_ path: String, relativeTo base: String = FileManager.default.currentDirectoryPath) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let absolute = expanded.hasPrefix("/") ? expanded : (base as NSString).appendingPathComponent(expanded)
        return URL(filePath: absolute).standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
            .trimmingTrailingSlash()
    }

    static func isBinary(_ data: Data) -> Bool {
        data.prefix(8192).contains(0)
    }

    /// Decodes text, preferring UTF-8 and falling back to Foundation's encoding detection.
    static func decode(_ data: Data) -> (text: String, encoding: String)? {
        if let text = String(data: data, encoding: .utf8) { return (text, "utf-8") }
        var converted: NSString?
        var lossy = ObjCBool(false)
        let raw = NSString.stringEncoding(for: data, encodingOptions: [.allowLossyKey: false], convertedString: &converted, usedLossyConversion: &lossy)
        guard raw != 0, let converted else { return nil }
        return (converted as String, String.localizedName(of: String.Encoding(rawValue: raw)))
    }
}

extension String {
    func trimmingTrailingSlash() -> String {
        count > 1 && hasSuffix("/") ? String(dropLast()) : self
    }
}

// MARK: - List directory

public struct ListDirectoryTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var path: String
        public var includeHidden: Bool
        public var limit: Int

        public init(path: String, includeHidden: Bool = false, limit: Int = 500) {
            self.path = path
            self.includeHidden = includeHidden
            self.limit = limit
        }
    }

    public struct Entry: Codable, Sendable, Hashable {
        public var name: String
        public var kind: String
        public var size: Int?
    }

    public struct Output: Codable, Sendable {
        public var path: String
        public var entries: [Entry]
        public var totalEntries: Int
    }

    public let descriptor = ToolDescriptor(
        name: "files.list",
        purpose: "List a directory without reading file contents.",
        capability: .files,
        maximumRisk: .readOnly,
        retrySafety: .readOnly,
        timeout: .seconds(10)
    )

    public init() {}

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        ToolEffects(effects: .localRead, paths: [FileSystemPaths.canonical(arguments.path)])
    }

    public func describe(_ arguments: Arguments) -> String {
        FileSystemPaths.canonical(arguments.path)
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let path = FileSystemPaths.canonical(arguments.path)
        let url = URL(filePath: path)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: arguments.includeHidden ? [] : [.skipsHiddenFiles])
        } catch {
            throw TaskFailure(.invalidInput, "Cannot list \(path): \(error.localizedDescription)")
        }
        let entries = contents.map { item -> Entry in
            let values = try? item.resourceValues(forKeys: Set(keys))
            let kind = values?.isSymbolicLink == true ? "symlink" : (values?.isDirectory == true ? "directory" : "file")
            return Entry(name: item.lastPathComponent, kind: kind, size: kind == "file" ? values?.fileSize : nil)
        }.sorted { ($0.kind == "directory" ? 0 : 1, $0.name.lowercased()) < ($1.kind == "directory" ? 0 : 1, $1.name.lowercased()) }

        let limit = max(1, arguments.limit)
        let kept = Array(entries.prefix(limit))
        let truncation = entries.count > limit
            ? Truncation(originalSize: entries.count, retainedRange: 1 ... limit, continuation: nil)
            : nil
        return ToolOutcome(
            Output(path: path, entries: kept, totalEntries: entries.count),
            sources: [SourceReference(kind: .file, identity: path, retrievedAt: Date())],
            truncation: truncation,
            warnings: truncation.map { _ in [.truncated("Showing \(limit) of \(entries.count) entries.")] } ?? []
        )
    }
}

// MARK: - Read file

public struct ReadFileTool: MinieTool {
    public static let defaultMaxBytes = 256 << 10

    public struct Arguments: Codable, Sendable {
        public var path: String
        /// 1-based first line to return.
        public var startLine: Int
        public var maxBytes: Int

        public init(path: String, startLine: Int = 1, maxBytes: Int = ReadFileTool.defaultMaxBytes) {
            self.path = path
            self.startLine = startLine
            self.maxBytes = maxBytes
        }
    }

    public struct Output: Codable, Sendable {
        public var path: String
        public var text: String
        public var encoding: String
        /// 1-based inclusive lines retained, or nil for an empty file.
        public var lines: ClosedRange<Int>?
        public var totalLines: Int
        public var totalBytes: Int
        /// Digest of the whole file snapshot the text came from.
        public var digest: String
        public var truncated: Bool
    }

    public let descriptor = ToolDescriptor(
        name: "files.read",
        purpose: "Read a bounded range of a text file.",
        capability: .files,
        maximumRisk: .readOnly,
        retrySafety: .readOnly,
        timeout: .seconds(10)
    )

    public init() {}

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        guard arguments.startLine >= 1 else { throw TaskFailure(.invalidInput, "startLine must be at least 1.") }
        return ToolEffects(effects: .localRead, paths: [FileSystemPaths.canonical(arguments.path)])
    }

    public func describe(_ arguments: Arguments) -> String {
        FileSystemPaths.canonical(arguments.path)
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let path = FileSystemPaths.canonical(arguments.path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw TaskFailure(.invalidInput, "\(path) is not a readable file.")
        }
        let data: Data
        do {
            data = try Data(contentsOf: URL(filePath: path), options: .mappedIfSafe)
        } catch {
            throw TaskFailure(.invalidInput, "Cannot read \(path): \(error.localizedDescription)")
        }
        guard !FileSystemPaths.isBinary(data) else {
            throw TaskFailure(.unsupportedCapability, "\(path) looks binary; a content extractor (PDFKit, Vision) is required.", details: ["path": path])
        }
        guard let (text, encoding) = FileSystemPaths.decode(data) else {
            throw TaskFailure(.invalidInput, "Cannot determine the text encoding of \(path).")
        }
        let digest = ContentDigest.sha256(data)
        let allLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let totalLines = text.isEmpty ? 0 : (text.hasSuffix("\n") ? allLines.count - 1 : allLines.count)

        var retained: [Substring] = []
        var bytes = 0
        var lineIndex = arguments.startLine - 1
        while lineIndex < totalLines {
            let line = allLines[lineIndex]
            let cost = line.utf8.count + 1
            if bytes + cost > arguments.maxBytes, !retained.isEmpty { break }
            retained.append(line)
            bytes += cost
            lineIndex += 1
        }
        let range: ClosedRange<Int>? = retained.isEmpty ? nil : arguments.startLine ... (arguments.startLine + retained.count - 1)
        let truncated = (range?.upperBound ?? 0) < totalLines || arguments.startLine > 1
        let output = Output(
            path: path,
            text: retained.joined(separator: "\n"),
            encoding: encoding,
            lines: range,
            totalLines: totalLines,
            totalBytes: data.count,
            digest: digest,
            truncated: truncated
        )
        let truncation = truncated ? Truncation(
            originalSize: data.count,
            retainedRange: range ?? 0 ... 0,
            continuation: (range?.upperBound).flatMap { $0 < totalLines ? "startLine=\($0 + 1)" : nil }
        ) : nil
        return ToolOutcome(
            output,
            sources: [.file(path: path, lines: range, digest: digest)],
            truncation: truncation,
            warnings: truncated ? [.truncated("Read lines \(range.map { "\($0.lowerBound)-\($0.upperBound)" } ?? "none") of \(totalLines) in \(path).")] : []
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
        return ToolEffects(effects: [.localRead, .localMutation], paths: [FileSystemPaths.canonical(arguments.path)])
    }

    public func describe(_ arguments: Arguments) -> String {
        "\(FileSystemPaths.canonical(arguments.path)): replace \(arguments.find.debugDescription) with \(arguments.replacement.debugDescription)"
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let path = FileSystemPaths.canonical(arguments.path)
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
        guard let (text, encoding) = FileSystemPaths.decode(current), encoding == "utf-8" else {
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
