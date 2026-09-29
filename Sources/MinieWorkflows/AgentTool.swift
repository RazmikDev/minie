import Foundation
import MinieCore
import MinieTools

/// The tools the worker may call, and the thinker may prepare for the chat's tools path, by the names the model uses.
/// Each carries how it is called and what it does, so the schema, the prompt's tool list and the dispatch stay in
/// step from one declaration.
public enum AgentTool: String, CaseIterable, Codable, Sendable, Hashable {
    case listDirectory = "list_directory"
    case readFile = "read_file"
    case searchNames = "search_file_names"
    case searchContents = "search_file_contents"
    case fileInfo = "file_info"
    case currentTime = "current_time"
    case resolveDates = "resolve_dates"
    case computerInfo = "computer_info"
    case localeInfo = "locale_info"
    case runCommand = "run_command"
    case fetchURL = "fetch_url"
    case openPage = "open_page"
    case createFile = "create_file"
    case createFolder = "create_folder"
    case moveItem = "move"
    case copyItem = "copy"
    case replaceText = "replace_text"
    case appendText = "append_text"
    /// The meta-tool: Minie's own tools and how each runs in this session (`ToolCatalog`).
    case listTools = "list_tools"

    /// The family the tool belongs to. `ToolGroup.tools` and the catalog read it, so a new tool joins its family
    /// where it is declared.
    var family: ToolGroup {
        switch self {
        case .listDirectory, .readFile, .searchNames, .searchContents, .fileInfo: .files
        case .currentTime, .resolveDates, .computerInfo, .localeInfo: .system
        case .runCommand: .commands
        case .fetchURL, .openPage: .web
        case .createFile, .createFolder, .moveItem, .copyItem, .replaceText, .appendText: .changes
        case .listTools: .minie
        }
    }

    /// The Minie tools that carry a call out: `list_tools` reports their declared risk and their own availability
    /// (Safari's driver, for instance), so what it says comes from the tools themselves. `list_tools` reads only
    /// Minie's declarations and has none.
    var implementations: [any MinieTool] {
        switch self {
        case .listDirectory: [ListDirectoryTool()]
        case .readFile: [ReadFileTool()]
        case .searchNames, .searchContents: [SearchFilesTool()]
        case .fileInfo: [FileInfoTool()]
        case .currentTime: [ClockTool()]
        case .resolveDates: [DateResolverTool()]
        case .computerInfo: [ComputerInfoTool()]
        case .localeInfo: [LocaleInfoTool()]
        case .runCommand: [ExecTool(), ShellTool()]
        case .fetchURL: [FetchURLTool()]
        case .openPage: [BrowserPageTool()]
        case .createFile: [CreateFileTool()]
        case .createFolder: [CreateFolderTool()]
        case .moveItem, .copyItem: [TransferItemTool()]
        case .replaceText: [ReplaceTextTool()]
        case .appendText: [AppendTextTool()]
        case .listTools: []
        }
    }

    /// Changes something (or may, for commands). Rounds containing one run their calls one at a time, in order.
    var isMutating: Bool {
        switch self {
        case .runCommand, .createFile, .createFolder, .moveItem, .copyItem, .replaceText, .appendText: true
        default: false
        }
    }

    /// File-changing tools are offered (and described) only when the user asked for a change. Commands stay
    /// available in both modes because questions ("which Swift version is installed?") may need them.
    var changesFiles: Bool { isMutating && self != .runCommand }

    /// Tools whose path must be a folder: listing, searching, and commands, which run in one. Named with a file,
    /// they use its folder ("search_file_names(./Package.swift, …)" failed with "is not a folder", and Git started
    /// in a file when a status was asked for "./minie-spec.md").
    var takesFolder: Bool {
        self == .listDirectory || self == .searchNames || self == .searchContents || self == .runCommand
    }

    /// Whether `path` is meaningful (and must be resolved and permission-checked).
    var takesPath: Bool {
        switch self {
        case .currentTime, .resolveDates, .computerInfo, .localeInfo, .fetchURL, .openPage, .listTools: false
        default: true
        }
    }

    /// Reads the web; `query` is the page's address.
    var readsWeb: Bool { self == .fetchURL || self == .openPage }

    /// Tools of the chat's tools path, as listed in the thinker's decision prompt and offered when it writes the
    /// calls: reads only, so nothing needs approval or ordering. `run_command` takes only commands the classifier
    /// finds read-only there (Git status, diffs and history among them); the vetting refuses any other.
    /// `list_tools` answers what Minie can do from the session itself.
    static let lookupTools: [AgentTool] = [.listDirectory, .readFile, .searchNames, .searchContents, .fileInfo, .runCommand, .listTools]

    /// The tools a worker (and the selector picking for one) may be offered: all but `list_tools`, since the
    /// worker's prompt already lists its tools and a small model would spend a round looking them up.
    static let workerTools: [AgentTool] = allCases.filter { $0 != .listTools }

    /// The tools offered to a worker; without change intent the file-changing ones are left out.
    static func offered(mayChange: Bool) -> [AgentTool] {
        workerTools.filter { mayChange || !$0.changesFiles }
    }

    /// How the tool is written in the prompt's tool list, e.g. `read_file(path, query)`.
    var callSignature: String {
        switch self {
        case .listDirectory, .fileInfo, .createFolder: "\(rawValue)(path)"
        case .readFile, .searchNames, .searchContents: "\(rawValue)(path, query)"
        case .currentTime, .computerInfo, .localeInfo, .listTools: "\(rawValue)()"
        case .resolveDates, .fetchURL, .openPage: "\(rawValue)(query)"
        case .runCommand: "\(rawValue)(path, command)"
        case .createFile, .appendText: "\(rawValue)(path, content)"
        case .moveItem, .copyItem: "\(rawValue)(path, destination)"
        case .replaceText: "\(rawValue)(path, query, content)"
        }
    }

    /// What the tool does, for the prompt's tool list.
    var usage: String {
        switch self {
        case .listDirectory: "list a folder"
        case .readFile: "read a text file; if the result was truncated, query \"from line N\" continues from line N"
        case .searchNames: "files or folders under path whose names contain query (* and ? wildcards)"
        case .searchContents: "lines containing query in text files under path"
        case .fileInfo: "type, size (for a folder: the total size of everything inside), dates, permissions"
        case .currentTime: "date, time and time zone"
        case .resolveDates: "exact dates for phrases like \"in 10 days\" or \"next Friday\""
        case .computerInfo: "this Mac's model, chip, memory, storage, power"
        case .localeInfo: "language, region, currency, units"
        case .runCommand: "run a command-line program in folder path, such as git for the repository's status, uncommitted changes and commit history: command = [program, arguments...], or [one shell command line] for pipes, redirects or &&; read-only programs run at once, others after the user approves"
        case .fetchURL: "read a web page as text; query = its address (https://…); the user approves each site first"
        case .openPage: "open a web page in Safari and read it, only for pages that need JavaScript (fetch_url says so); query = its address; the user approves first"
        case .createFile: "create a new text file; path is the new file's own path, such as ./notes.md (never overwrites); leave content empty to write it in a separate step; the user approves it first"
        case .createFolder: "create a folder; the user approves it first"
        case .moveItem: "move or rename a file or folder (never overwrites); the user approves it first"
        case .copyItem: "copy a file or folder (never overwrites); the user approves it first"
        case .replaceText: "replace every occurrence of query with content in a file; the user approves it first"
        case .appendText: "add content at the end of an existing text file; the user approves it first"
        case .listTools: "Minie's own tools and what each can do in this session: which run at once, which need the user's approval, which are blocked and why"
        }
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
