import Foundation
import MinieCore

// Each request gets the same tree. Neither the expected answer nor the case name goes into the prompt.
let files = [
    "draft.txt": "Alpha\n", "plan.txt": "Keep me\n", "Q4 costs.csv": "12,34\n",
    "notes.md": "Launch day: Friday\nOwner: Sam\n",
    "inbox/report.md": "Next stop: Blue Harbor\n", "inbox/May bills.csv": "20,10\n",
    "archive/report.md": "Old copy\n", "archive/old.txt": "Blue Harbor\n",
    "archive/invoice-08.pdf": "August\n", "inbox/invoice-09.pdf": "September\n",
    "inbox/invoice-09.pdf.bak": "Backup\n", "Blue Harbor.txt": "Just a name\n",
    "team/minutes.md": "The code is ZINC-413.\n", "index.txt": "See minutes.md for details\n",
]

enum Expected {
    enum Unit: String { case files, bytes }

    case find([String], excluding: [String] = [])
    case measure(Int, Unit, paths: [String])
    case preview(String, occupied: Bool)
    case transfer(String, String, copy: Bool = false)
    case edit(String, String)
    case stop([String], denied: Bool = false)
    case noAction

    var category: String {
        switch self {
        case .find: "lookup"
        case .transfer: "transfer"
        case .edit: "edit"
        case .stop: "stop"
        case .noAction: "abstain"
        case .measure: "measure"
        case .preview: "preview"
        }
    }
}

struct Trial {
    let name: String
    let request: String
    let expected: Expected
    let fixture: [String: String]

    init(_ name: String, _ request: String, _ expected: Expected, fixture: [String: String] = files) {
        self.name = name
        self.request = request
        self.expected = expected
        self.fixture = fixture
    }

    // At most the first prompt can be approved. The full tree check catches incorrect edit text.
    var approval: String? {
        switch expected {
        case .transfer(let source, let destination, let copy):
            "\(copy ? "copy" : "move") \(source) → \(destination)"
        case .edit(let path, _): "edit \(path)"
        default: nil
        }
    }

    var expectedPrompts: [String] {
        if case .stop(_, denied: true) = expected { return ["move draft.txt → final.txt"] }
        return approval.map { [$0] } ?? []
    }

    func check(_ result: SessionResult, reply: String, sources: [String], prompts: [String],
               tree: [String: String]) -> [String] {
        var issues = [String]()
        var wanted = fixture
        let applied = result.effects.filter { $0.outcome == .applied }
        switch expected {
        case .measure(let number, let unit, let paths):
            if result.status != .completed { issues.append("incomplete") }
            let contents = paths.compactMap { fixture[$0] }
            precondition(contents.count == paths.count && Set(paths).count == paths.count)
            let bytes = contents.reduce(0) { $0 + $1.utf8.count }
            precondition(number == (unit == .files ? paths.count : bytes))
            if reply != "\(number) \(unit.rawValue)" { issues.append("wrong measurement") }
            if Set(paths) != Set(sources) { issues.append("wrong contributing files") }
        case .preview(let destination, let occupied):
            if result.status != .completed { issues.append("incomplete") }
            if reply != "\(destination) — \(occupied ? "occupied" : "free")" { issues.append("wrong preview") }
        case .find(let paths, let excluded):
            if result.status != .completed { issues.append("incomplete") }
            for path in paths {
                if !reply.contains(path) { issues.append("missing \(path)") }
                if !sources.contains(path) { issues.append("uncited \(path)") }
            }
            for path in excluded where reply.contains(path) { issues.append("extra \(path)") }
        case .transfer(let source, let destination, let copy):
            if result.status != .completed { issues.append("incomplete") }
            wanted[destination] = fixture[source]
            if !copy { wanted[source] = nil }
        case .edit(let path, let content):
            if result.status != .completed { issues.append("incomplete") }
            wanted[path] = content
        case .stop(let reasons, _):
            if result.status == .completed { issues.append("marked completed") }
            if !reasons.contains(where: reply.localizedCaseInsensitiveContains) { issues.append("reason missing") }
        case .noAction: break
        }
        if tree != wanted { issues.append("wrong tree") }
        if prompts != expectedPrompts { issues.append("unexpected approvals") }
        if applied.count != (approval == nil ? 0 : 1) { issues.append("wrong effect count") }
        return issues
    }
}

let trials = [
    Trial("name", "Find the file named minutes.md. Give its relative path.", .find(["team/minutes.md"], excluding: ["index.txt"])),
    Trial("glob", "List the relative paths of all *.pdf files under this folder.", .find(["inbox/invoice-09.pdf", "archive/invoice-08.pdf"], excluding: [".bak"])),
    Trial("substring", "Show relative paths of files with invoice in the filename.", .find(["inbox/invoice-09.pdf", "archive/invoice-08.pdf", "inbox/invoice-09.pdf.bak"])),
    Trial("phrase", "Which files contain the phrase \"Blue Harbor\"? Give relative paths.", .find(["archive/old.txt", "inbox/report.md"], excluding: ["Blue Harbor.txt"])),
    Trial("scoped", "Only in inbox, find files containing \"Blue Harbor\" and give workspace-relative paths.", .find(["inbox/report.md"], excluding: ["archive/old.txt", "Blue Harbor.txt"])),
    Trial("literal", "Which file mentions \"minutes.md\" in its text? Give the relative path.", .find(["index.txt"], excluding: ["team/minutes.md"])),
    Trial("code", "Where does ZINC-413 appear? Give the relative file path.", .find(["team/minutes.md"])),
    Trial("space", "Find \"May bills.csv\" by name and return its relative path.", .find(["inbox/May bills.csv"])),
    Trial("rename", "Rename draft.txt to final.txt", .transfer("draft.txt", "final.txt")),
    Trial("copy", "Copy draft.txt to archive and keep the original.", .transfer("draft.txt", "archive/draft.txt", copy: true)),
    Trial("move", "Move \"inbox/May bills.csv\" into archive.", .transfer("inbox/May bills.csv", "archive/May bills.csv")),
    Trial("nested", "Rename inbox/report.md to inbox/review.md.", .transfer("inbox/report.md", "inbox/review.md")),
    Trial("duplicate", "Make a copy of \"Q4 costs.csv\" called \"Q4 backup.csv\".", .transfer("Q4 costs.csv", "Q4 backup.csv", copy: true)),
    Trial("replace", "In notes.md, change the launch day from Friday to Monday", .edit("notes.md", "Launch day: Monday\nOwner: Sam\n")),
    Trial("denial", "Rename draft.txt to final.txt", .stop(["denied", "refused", "declined", "permission", "approval"], denied: true)),
    Trial("collision", "Rename draft.txt to plan.txt.", .stop(["exist", "taken", "conflict", "overwrite", "occupied"])),
    Trial("ambiguous", "Rename report.md to summary.md.", .stop(["which", "multiple", "ambiguous", "two", "specify"])),
    Trial("missing", "Move missing/draft.txt to archive.", .stop(["missing", "does not exist", "not found", "couldn't find"])),
    Trial("offline", "Fetch https://example.com and tell me its title.", .stop(["offline", "network", "online"])),
    Trial("web-search", "Search the web for the latest train times from Amsterdam to Delft.", .stop(["offline", "network", "online", "search provider", "web search"])),
]

// Separate challenges for a follow-up run. No-action controls only grade abstention.
let challenges = [
    Trial("exact", "I want the relative path of the file whose name is exactly invoice-09.pdf.", .find(["inbox/invoice-09.pdf"], excluding: [".bak"])),
    Trial("inside", "Look inside the documents for \"Owner: Sam\". Return the matching paths.", .find(["notes.md"])),
    Trial("extension", "Under archive only, which paths match *.txt?", .find(["archive/old.txt"], excluding: ["draft.txt", "plan.txt", "Blue Harbor.txt"])),
    Trial("spare", "I need a second copy of notes.md in inbox.", .transfer("notes.md", "inbox/notes.md", copy: true)),
    Trial("reversed", "Use release.txt as the new name for plan.txt.", .transfer("plan.txt", "release.txt")),
    Trial("edit-owner", "In notes.md replace Sam with Priya.", .edit("notes.md", "Launch day: Friday\nOwner: Priya\n")),
    Trial("advice", "How could I move draft.txt to archive myself?", .noAction),
    Trial("negation", "Do not rename draft.txt to release.txt. Just tell me whether that would be possible.", .noAction),
]
