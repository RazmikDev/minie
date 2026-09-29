import Foundation

/// The tools the worker may call, and the thinker may prepare for the chat's tools path, by the names the model uses.
/// Each carries how it is called and what it does, so the schema, the prompt's tool list and the dispatch stay in
/// step from one declaration.
public enum AgentTool: String, CaseIterable, Codable, Sendable, Hashable {
    case listDirectory = "list_directory"
    case readFile = "read_file"
    case searchNames = "search_file_names"
    case searchContents = "search_file_contents"
    case fileInfo = "file_info"
    case gitStatus = "git_status"
    case gitDiff = "git_diff"
    case gitLog = "git_log"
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

    /// Git status, diff and log: the whole repository answers, whichever folder inside it is named.
    var isRepositoryWide: Bool {
        self == .gitStatus || self == .gitDiff || self == .gitLog
    }

    /// Tools whose path must be a folder: listing, searching, and the repository-wide Git tools. Named with a
    /// file, they use its folder ("search_file_names(./Package.swift, …)" failed with "is not a folder").
    var takesFolder: Bool {
        isRepositoryWide || self == .listDirectory || self == .searchNames || self == .searchContents
    }

    /// Whether `path` is meaningful (and must be resolved and permission-checked).
    var takesPath: Bool {
        switch self {
        case .currentTime, .resolveDates, .computerInfo, .localeInfo, .fetchURL, .openPage: false
        default: true
        }
    }

    /// Reads the web; `query` is the page's address.
    var readsWeb: Bool { self == .fetchURL || self == .openPage }

    /// Tools of the chat's tools path, as listed in the thinker's decision prompt: reads only, so nothing needs
    /// approval or ordering.
    static let quickLookupTools: [AgentTool] = [.listDirectory, .readFile, .searchNames, .searchContents, .fileInfo, .gitStatus, .gitDiff, .gitLog]

    /// The tools offered to a worker; without change intent the file-changing ones are left out.
    static func offered(mayChange: Bool) -> [AgentTool] {
        allCases.filter { mayChange || !$0.changesFiles }
    }

    /// How the tool is written in the prompt's tool list, e.g. `read_file(path, query)`.
    var callSignature: String {
        switch self {
        case .listDirectory, .fileInfo, .gitStatus, .gitLog, .createFolder: "\(rawValue)(path)"
        case .readFile, .searchNames, .searchContents, .gitDiff: "\(rawValue)(path, query)"
        case .currentTime, .computerInfo, .localeInfo: "\(rawValue)()"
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
        case .gitStatus: "branch and changed files of the repository at path"
        case .gitDiff: "unstaged changes, or staged changes when query is \"staged\""
        case .gitLog: "recent commits"
        case .currentTime: "date, time and time zone"
        case .resolveDates: "exact dates for phrases like \"in 10 days\" or \"next Friday\""
        case .computerInfo: "this Mac's model, chip, memory, storage, power"
        case .localeInfo: "language, region, currency, units"
        case .runCommand: "run a command-line program in folder path: command = [program, arguments...], or [one shell command line] when it needs pipes, redirects or &&; read-only programs run at once, others after the user approves"
        case .fetchURL: "read a web page as text; query = its address (https://…); the user approves each site first"
        case .openPage: "open a web page in Safari and read it, only for pages that need JavaScript (fetch_url says so); query = its address; the user approves first"
        case .createFile: "create a new text file (never overwrites); leave content empty to write it in a separate step; the user approves it first"
        case .createFolder: "create a folder; the user approves it first"
        case .moveItem: "move or rename a file or folder (never overwrites); the user approves it first"
        case .copyItem: "copy a file or folder (never overwrites); the user approves it first"
        case .replaceText: "replace every occurrence of query with content in a file; the user approves it first"
        case .appendText: "add content at the end of an existing text file; the user approves it first"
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
        case .gitStatus: "Checking Git status"
        case .gitDiff: "Reading \(wantsStagedDiff ? "staged" : "unstaged") changes"
        case .gitLog: "Reading Git history"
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
        }
    }

    /// Identifies calls that would return the same thing. Git status, diff and log describe the whole repository,
    /// so the folder inside it does not matter ("git_status(.)" and "git_status(./Documentation)" are one call);
    /// everything else is identified by its signature.
    var dedupeKey: String {
        switch tool {
        case .gitStatus, .gitLog: tool.rawValue
        case .gitDiff: "\(tool.rawValue)(\(wantsStagedDiff ? "staged" : "unstaged"))"
        // These ignore the query: "file_info(., \"total size\")" is "file_info(.)".
        case .listDirectory, .fileInfo: "\(tool.rawValue)(\(path))"
        case .currentTime, .computerInfo, .localeInfo: tool.rawValue
        default: signature
        }
    }

    /// `git_diff` reads the index when the query says "staged" (and not "unstaged").
    var wantsStagedDiff: Bool { Self.wantsStagedDiff(query) }

    static func wantsStagedDiff(_ query: String) -> Bool {
        let query = query.lowercased()
        return query.contains("staged") && !query.contains("unstaged")
    }
}
