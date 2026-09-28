import Foundation
import MinieCore

public struct FileInfoTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var path: String
        public init(path: String) { self.path = path }
    }

    public struct Output: Codable, Sendable, Hashable {
        public var path: String
        public var kind: FileKind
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
        ToolEffects(effects: .localRead, paths: [CanonicalPath.resolved(arguments.path)])
    }

    public func describe(_ arguments: Arguments) -> String {
        CanonicalPath.resolved(arguments.path)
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
        let requested = CanonicalPath.standardized((path as NSString).expandingTildeInPath)
        let resolved = CanonicalPath.resolved(path)
        let manager = FileManager.default
        guard let attributes = try? manager.attributesOfItem(atPath: resolved) else {
            throw TaskFailure(.invalidInput, "\(resolved) does not exist or cannot be inspected.")
        }
        let type = attributes[.type] as? FileAttributeType
        let kind: FileKind = switch type {
        case .typeDirectory?: .directory
        case .typeRegular?: .file
        case .typeSymbolicLink?: .symlink
        default: .other
        }
        var size = (attributes[.size] as? NSNumber)?.intValue
        var lowerBound = false
        let items = kind == .directory ? (try? manager.contentsOfDirectory(atPath: resolved))?.count : nil
        if kind == .directory {
            let walked = folderSize(resolved)
            size = walked.bytes
            lowerBound = !walked.complete
        }
        let posix = (attributes[.posixPermissions] as? NSNumber)?.intValue
        let link = try? manager.destinationOfSymbolicLink(atPath: CanonicalPath.absolute(requested))

        let byteFormatter = ByteCountFormatter()
        var summary = "\(resolved) is a \(kind == .directory ? "folder" : kind.rawValue)"
        if kind == .file, let size { summary += " of \(byteFormatter.string(fromByteCount: Int64(size)))" }
        if let items { summary += " containing \(items) item\(items == 1 ? "" : "s")" }
        if kind == .directory, let size {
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
            sizeBytes: kind == .file || kind == .directory ? size : nil,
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
