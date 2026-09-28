import Darwin
import Foundation
import MinieCore

// MARK: - Search

/// Bounded search for file names or file contents under a root folder (spec §15.1, §13.1).
///
/// Skips hidden entries, build/cache directories and binary files by default, never follows symbolic links
/// (so a link cannot escape the granted root), and reports what it omitted instead of implying completeness.
public struct SearchFilesTool: MinieTool {
    public enum Mode: String, Codable, Sendable {
        case names, contents
    }

    public struct Arguments: Codable, Sendable {
        public var root: String
        public var query: String
        public var mode: Mode
        public var limit: Int
        public var maxDepth: Int
        public var includeHidden: Bool

        public init(root: String, query: String, mode: Mode, limit: Int = 50, maxDepth: Int = 12, includeHidden: Bool = false) {
            self.root = root
            self.query = query
            self.mode = mode
            self.limit = limit
            self.maxDepth = maxDepth
            self.includeHidden = includeHidden
        }
    }

    public struct Match: Codable, Sendable, Hashable {
        /// Path relative to the search root.
        public var path: String
        public var kind: String
        /// 1-based line number for content matches.
        public var line: Int?
        public var text: String?
    }

    public struct Output: Codable, Sendable {
        public var root: String
        public var query: String
        public var mode: Mode
        public var matches: [Match]
        public var scannedFiles: Int
        /// Directories skipped by default rules (build output, caches, VCS metadata).
        public var skippedDirectories: [String]
        public var skippedBinaryOrLarge: Int
        /// Search stopped early (match limit, file limit or depth); results are not exhaustive.
        public var incomplete: Bool
        public var incompleteReason: String?
    }

    /// Directory names skipped unless the root itself is one of them.
    public static let skippedDirectoryNames: Set<String> = [
        ".git", ".hg", ".svn", ".build", ".swiftpm", "DerivedData", "node_modules", "Pods", "Carthage",
        ".venv", "venv", "__pycache__", ".gradle", ".idea", ".next", "dist", "build", "target", ".cache",
    ]
    public static let maxScannedFiles = 20_000
    public static let maxContentFileBytes = 1 << 20
    static let maxMatchesPerFile = 5
    static let maxLineLength = 200

    public let descriptor = ToolDescriptor(
        name: "files.search",
        purpose: "Find files by name or by content under a folder.",
        capability: .files,
        maximumRisk: .readOnly,
        retrySafety: .readOnly,
        timeout: .seconds(30)
    )

    public init() {}

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        guard !arguments.query.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw TaskFailure(.invalidInput, "The search text must not be empty.")
        }
        return ToolEffects(effects: .localRead, paths: [FileSystemPaths.canonical(arguments.root)])
    }

    public func describe(_ arguments: Arguments) -> String {
        "\(arguments.mode == .names ? "file names matching" : "contents containing") \(arguments.query.debugDescription) under \(FileSystemPaths.canonical(arguments.root))"
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let root = FileSystemPaths.canonical(arguments.root)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw TaskFailure(.invalidInput, "\(root) is not a folder.")
        }
        let output = try search(root: root, arguments: arguments)
        var warnings: [TaskWarning] = []
        if output.incomplete {
            warnings.append(.truncated("Search results are incomplete: \(output.incompleteReason ?? "limit reached")."))
        }
        let sources = Set(output.matches.map(\.path)).sorted().prefix(20).map { relative in
            SourceReference(kind: .file, identity: (root as NSString).appendingPathComponent(relative), retrievedAt: Date())
        }
        return ToolOutcome(output, sources: Array(sources), warnings: warnings)
    }

    func search(root: String, arguments: Arguments) throws -> Output {
        let query = arguments.query.trimmingCharacters(in: .whitespaces)
        let isGlob = arguments.mode == .names && query.contains(where: { "*?[".contains($0) })
        // The path-based enumerator yields paths relative to `root` and attributes that do not follow symlinks,
        // so results stay correct even when `root` itself is reached through a link (/var → /private/var).
        guard let enumerator = FileManager.default.enumerator(atPath: root) else {
            throw TaskFailure(.toolExecutionFailed, "Cannot enumerate \(root).")
        }

        var output = Output(root: root, query: query, mode: arguments.mode, matches: [], scannedFiles: 0, skippedDirectories: [], skippedBinaryOrLarge: 0, incomplete: false)
        let limit = max(1, arguments.limit)
        var visited = 0

        while let relative = enumerator.nextObject() as? String {
            visited += 1
            if visited % 200 == 0, Task.isCancelled { throw CancellationError() }
            let name = (relative as NSString).lastPathComponent
            let attributes = enumerator.fileAttributes
            let type = attributes?[.type] as? FileAttributeType
            let depth = relative.split(separator: "/").count

            if type == .typeDirectory {
                if Self.skippedDirectoryNames.contains(name) {
                    enumerator.skipDescendants()
                    if output.skippedDirectories.count < 10 { output.skippedDirectories.append(relative) }
                    continue
                }
                if !arguments.includeHidden, name.hasPrefix(".") {
                    enumerator.skipDescendants()
                    continue
                }
                if depth >= arguments.maxDepth {
                    enumerator.skipDescendants()
                    output.incomplete = true
                    output.incompleteReason = "folders deeper than \(arguments.maxDepth) levels were not searched"
                }
                if arguments.mode == .names, Self.nameMatches(name, query: query, glob: isGlob) {
                    output.matches.append(Match(path: relative, kind: "directory", line: nil, text: nil))
                }
            } else {
                if !arguments.includeHidden, name.hasPrefix(".") { continue }
                output.scannedFiles += 1
                switch arguments.mode {
                case .names:
                    if Self.nameMatches(name, query: query, glob: isGlob) {
                        output.matches.append(Match(path: relative, kind: type == .typeSymbolicLink ? "symlink" : "file", line: nil, text: nil))
                    }
                case .contents:
                    // Never read through a symbolic link: its target may be outside the granted root.
                    guard type == .typeRegular else { continue }
                    guard let size = (attributes?[.size] as? NSNumber)?.intValue, size <= Self.maxContentFileBytes else {
                        output.skippedBinaryOrLarge += 1
                        continue
                    }
                    let url = URL(filePath: (root as NSString).appendingPathComponent(relative))
                    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !FileSystemPaths.isBinary(data),
                          let text = String(data: data, encoding: .utf8) else {
                        output.skippedBinaryOrLarge += 1
                        continue
                    }
                    var inFile = 0
                    var lineNumber = 0
                    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                        lineNumber += 1
                        guard line.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil else { continue }
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        output.matches.append(Match(path: relative, kind: "file", line: lineNumber, text: String(trimmed.prefix(Self.maxLineLength))))
                        inFile += 1
                        if inFile >= Self.maxMatchesPerFile || output.matches.count >= limit { break }
                    }
                }
            }
            if output.matches.count >= limit {
                output.incomplete = true
                output.incompleteReason = "stopped after \(limit) matches"
                break
            }
            if output.scannedFiles >= Self.maxScannedFiles {
                output.incomplete = true
                output.incompleteReason = "stopped after scanning \(Self.maxScannedFiles) files"
                break
            }
        }
        return output
    }

    static func nameMatches(_ name: String, query: String, glob: Bool) -> Bool {
        if glob {
            return fnmatch(query.lowercased(), name.lowercased(), 0) == 0
        }
        return name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}

// MARK: - Info

public struct FileInfoTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var path: String
        public init(path: String) { self.path = path }
    }

    public struct Output: Codable, Sendable, Hashable {
        public var path: String
        public var kind: String
        /// A file's size, or a folder's total size of the regular files below it (symlinks not followed).
        public var sizeBytes: Int?
        /// The folder walk stopped at `folderSizeLimit` files: `sizeBytes` is a lower bound.
        public var sizeIsLowerBound: Bool = false
        public var itemCount: Int?
        public var created: Date?
        public var modified: Date?
        public var permissions: String?
        public var readable: Bool
        public var writable: Bool
        public var symlinkTarget: String?
        public var summary: String
    }

    public let descriptor = ToolDescriptor(
        name: "files.info",
        purpose: "Metadata of a file or folder: type, size, dates, permissions.",
        capability: .files,
        maximumRisk: .readOnly,
        retrySafety: .readOnly,
        timeout: .seconds(5)
    )

    /// Files counted before a folder's total size is reported as a lower bound (keeps the walk within the timeout).
    public static let folderSizeLimit = 50_000

    public init() {}

    public func effects(for arguments: Arguments) throws -> ToolEffects {
        ToolEffects(effects: .localRead, paths: [FileSystemPaths.canonical(arguments.path)])
    }

    public func describe(_ arguments: Arguments) -> String {
        FileSystemPaths.canonical(arguments.path)
    }

    /// Total size of the regular files below `folder`, without following symlinks. Stops after `limit` files.
    static func folderSize(_ folder: String, limit: Int = folderSizeLimit) -> (bytes: Int, complete: Bool) {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.producesRelativePathURLs]) else {
            return (0, true)
        }
        var total = 0
        var files = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true else { continue }
            total += values.fileSize ?? 0
            files += 1
            if files >= limit { return (total, false) }
        }
        return (total, true)
    }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let output = try Self.info(arguments.path)
        return ToolOutcome(output, sources: [SourceReference(kind: .file, identity: output.path, retrievedAt: Date())])
    }

    static func info(_ path: String) throws -> Output {
        let requested = ((path as NSString).expandingTildeInPath as NSString).standardizingPath
        let resolved = FileSystemPaths.canonical(path)
        let manager = FileManager.default
        guard let attributes = try? manager.attributesOfItem(atPath: resolved) else {
            throw TaskFailure(.invalidInput, "\(resolved) does not exist or cannot be inspected.")
        }
        let type = attributes[.type] as? FileAttributeType
        let kind = switch type {
        case .typeDirectory?: "folder"
        case .typeRegular?: "file"
        case .typeSymbolicLink?: "symlink"
        default: "other"
        }
        var size = (attributes[.size] as? NSNumber)?.intValue
        var lowerBound = false
        let items = kind == "folder" ? (try? manager.contentsOfDirectory(atPath: resolved))?.count : nil
        if kind == "folder" {
            let walked = folderSize(resolved)
            size = walked.bytes
            lowerBound = !walked.complete
        }
        let posix = (attributes[.posixPermissions] as? NSNumber)?.intValue
        let link = (try? manager.destinationOfSymbolicLink(atPath: requested.hasPrefix("/") ? requested : (manager.currentDirectoryPath as NSString).appendingPathComponent(requested)))

        let byteFormatter = ByteCountFormatter()
        var summary = "\(resolved) is a \(kind)"
        if kind == "file", let size { summary += " of \(byteFormatter.string(fromByteCount: Int64(size)))" }
        if let items { summary += " containing \(items) item\(items == 1 ? "" : "s")" }
        if kind == "folder", let size {
            summary += lowerBound
                ? ", at least \(byteFormatter.string(fromByteCount: Int64(size))) in total (only the first \(folderSizeLimit) files were counted)"
                : ", \(byteFormatter.string(fromByteCount: Int64(size))) in total"
        }
        if let modified = attributes[.modificationDate] as? Date { summary += ", modified \(modified.formatted(date: .abbreviated, time: .shortened))" }
        if let created = attributes[.creationDate] as? Date { summary += ", created \(created.formatted(date: .abbreviated, time: .shortened))" }
        if let posix { summary += ", permissions \(permissionString(posix))" }
        if let link { summary += ", linked from \(requested) to \(link)" }
        summary += "."

        return Output(
            path: resolved,
            kind: kind,
            sizeBytes: kind == "file" || kind == "folder" ? size : nil,
            sizeIsLowerBound: lowerBound,
            itemCount: items,
            created: attributes[.creationDate] as? Date,
            modified: attributes[.modificationDate] as? Date,
            permissions: posix.map(permissionString),
            readable: manager.isReadableFile(atPath: resolved),
            writable: manager.isWritableFile(atPath: resolved),
            symlinkTarget: link,
            summary: summary
        )
    }

    static func permissionString(_ mode: Int) -> String {
        let symbols = ["r", "w", "x"]
        var text = ""
        for shift in stride(from: 6, through: 0, by: -3) {
            for (index, symbol) in symbols.enumerated() {
                text += mode & (1 << (shift + 2 - index)) != 0 ? symbol : "-"
            }
        }
        return text + String(format: " (%o)", mode & 0o777)
    }
}
