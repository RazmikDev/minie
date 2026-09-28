import Foundation
import MinieCore

/// What a path points at, as every file tool reports it.
public enum FileKind: String, Codable, Sendable, Hashable {
    case file, directory, symlink, other
}

/// Text decoding shared by the tools that read file contents.
enum TextFile {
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
        public var kind: FileKind
        public var size: Int?

        /// The name as listings show it: folders carry a trailing slash.
        public var displayName: String { kind == .directory ? name + "/" : name }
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
        ToolEffects(effects: .localRead, paths: [CanonicalPath.resolved(arguments.path)])
    }

    public func describe(_ arguments: Arguments) -> String {
        CanonicalPath.resolved(arguments.path)
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let path = CanonicalPath.resolved(arguments.path)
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
            let kind: FileKind = values?.isSymbolicLink == true ? .symlink : (values?.isDirectory == true ? .directory : .file)
            return Entry(name: item.lastPathComponent, kind: kind, size: kind == .file ? values?.fileSize : nil)
        }.sorted { ($0.kind == .directory ? 0 : 1, $0.name.lowercased()) < ($1.kind == .directory ? 0 : 1, $1.name.lowercased()) }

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
        return ToolEffects(effects: .localRead, paths: [CanonicalPath.resolved(arguments.path)])
    }

    public func describe(_ arguments: Arguments) -> String {
        CanonicalPath.resolved(arguments.path)
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let path = CanonicalPath.resolved(arguments.path)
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
        guard !TextFile.isBinary(data) else {
            throw TaskFailure(.unsupportedCapability, "\(path) looks binary; a content extractor (PDFKit, Vision) is required.", details: ["path": path])
        }
        guard let (text, encoding) = TextFile.decode(data) else {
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
