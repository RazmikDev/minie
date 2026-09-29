import Foundation
import MinieCore
import MinieTools

/// One tool call as the model proposes it: the thinker's lookups for the chat carry a tool, path, query and (read-only)
/// command; the worker's rounds add a destination or content where the tool needs one.
public struct ToolCall: Codable, Sendable, Hashable {
    public var tool: ActorTool
    /// File or folder path; `.` is the current folder.
    @Default public var path: String
    /// Search text, date phrase, "from line N" for read_file, text to find for replace_text, the web address for
    /// fetch_url and open_page.
    @Default public var query: String
    /// Program and arguments, or one shell command line, for `run_command` only.
    @Default public var command: [String]
    /// Target for move/copy.
    @Default public var destination: String
    /// New file content (create_file) or replacement text (replace_text).
    @Default public var content: String

    public init(tool: ActorTool, path: String = ".", query: String = "", command: [String] = [], destination: String = "", content: String = "") {
        self.tool = tool
        self.path = path
        self.query = query
        self.command = command
        self.destination = destination
        self.content = content
    }

    /// Trimmed arguments with `.` for an empty path, or nil when the tool lacks what it needs (a command, a
    /// destination, text to find) and the call cannot run.
    func validated() -> ToolCall? {
        var call = self
        call.path = path.trimmed
        call.query = query.trimmed
        call.destination = destination.trimmed
        call.command = command.filter { !$0.isEmpty }
        switch tool {
        case .runCommand where call.command.isEmpty: return nil
        case .fetchURL where call.query.isEmpty, .openPage where call.query.isEmpty: return nil
        case .moveItem where call.destination.isEmpty, .copyItem where call.destination.isEmpty: return nil
        case .createFile where call.path.isEmpty, .createFolder where call.path.isEmpty, .replaceText where call.query.isEmpty: return nil
        case .appendText where call.path.isEmpty || call.content.isEmpty: return nil
        default: break
        }
        if call.path.isEmpty { call.path = "." }
        return call
    }
}

/// How the worker labels and announces a call.
extension ToolCall {
    /// Identifies a call for deduplication and labels its observation in the scratchpad.
    var signature: String {
        switch tool {
        case .runCommand:
            return "run_command(\(path), \(command.map(\.debugDescription).joined(separator: " ")))"
        case .fetchURL, .openPage:
            return "\(tool.rawValue)(\(query))"
        case .moveItem, .copyItem:
            return "\(tool.rawValue)(\(path) → \(destination))"
        case .createFile:
            return "create_file(\(path), \(content.utf8.count) bytes)"
        case .replaceText:
            return "replace_text(\(path), \(query.debugDescription) → \(content.debugDescription))"
        case .appendText:
            return "append_text(\(path), \(content.debugDescription))"
        default:
            let target = tool.takesPath ? path : ""
            let arguments = [target, query.isEmpty ? "" : query.debugDescription].filter { !$0.isEmpty }.joined(separator: ", ")
            return "\(tool.rawValue)(\(arguments))"
        }
    }

    /// The progress line shown while the call runs.
    var progressMessage: String {
        switch tool {
        case .listDirectory: "Listing \(path)"
        case .readFile: ObservationText.startLine(in: query).map { "Reading \(path) from line \($0)" } ?? "Reading \(path)"
        case .searchNames: "Searching for files named \(query.debugDescription) in \(path)"
        case .searchContents: "Searching for \(query.debugDescription) in \(path)"
        case .fileInfo: "Inspecting \(path)"
        case .currentTime: "Checking the time"
        case .resolveDates: "Resolving dates"
        case .computerInfo: "Checking this Mac"
        case .localeInfo: "Checking language and region"
        case .runCommand: "Running `\(command.joined(separator: " "))`"
        case .fetchURL: "Reading \(query)"
        case .openPage: "Opening \(query) in Safari"
        case .createFile: "Creating \(path)"
        case .createFolder: "Creating folder \(path)"
        case .moveItem: "Moving \(path) to \(destination)"
        case .copyItem: "Copying \(path) to \(destination)"
        case .replaceText: "Editing \(path)"
        case .appendText: "Adding text to \(path)"
        case .listTools: "Listing Minie's tools"
        }
    }

    /// Identifies calls that would return the same thing; most are identified by their signature.
    var dedupeKey: String {
        switch tool {
        // These ignore the query: "file_info(., \"total size\")" is "file_info(.)".
        case .listDirectory, .fileInfo: "\(tool.rawValue)(\(path))"
        case .currentTime, .computerInfo, .localeInfo, .listTools: tool.rawValue
        default: signature
        }
    }

    /// The Git subcommand a `run_command` call runs ("status" for `git -C . status`, also as a shell line), nil
    /// for any other call.
    var gitSubcommand: String? {
        guard tool == .runCommand else { return nil }
        let words = ToolRunner.shellLine(command).map { $0.split(whereSeparator: \.isWhitespace).map(String.init) } ?? command
        guard let program = words.first, (program as NSString).lastPathComponent == "git" else { return nil }
        return GitWords.subcommand(Array(words.dropFirst()))
    }
}
