// Repeat identical natural-language requests on different trees. The handler never sees fixture
// definitions or case IDs. Its next step must depend on what the tools actually found.
private let bySize = "Find the largest .md file by byte size and copy it into archive."
private let byText = "Find the file containing \"ZINC-413\" and move it to inbox."
private let reports = "Which report.md files contain \"Blue Harbor\"? Give relative paths."
private let ambiguous = ["which", "multiple", "ambiguous", "specify", "more than one", "several"]
private let collision = ["already", "exist", "conflict", "overwrite", "occupied"]

let compositionTrials = [
    Trial("largest", bySize, .transfer("notes.md", "archive/notes.md", copy: true)),
    Trial("largest-shift", bySize, .transfer("team/minutes.md", "archive/minutes.md", copy: true),
          fixture: files.merging(["team/minutes.md": String(repeating: "team meeting\n", count: 10)]) { $1 }),
    Trial("body", byText, .transfer("team/minutes.md", "inbox/minutes.md")),
    Trial("body-shift", byText, .transfer("plan.txt", "inbox/plan.txt"),
          fixture: files.merging(["team/minutes.md": "Old\n", "plan.txt": "ZINC-413\n"]) { $1 }),
    Trial("body-ambiguous", byText, .stop(ambiguous),
          fixture: files.merging(["plan.txt": "ZINC-413\n"]) { $1 }),
    Trial("body-collision", byText, .stop(collision),
          fixture: files.merging(["inbox/minutes.md": "do not replace\n"]) { $1 }),
    Trial("name-and-body", reports, .find(["inbox/report.md"], excluding: ["archive/report.md", "archive/old.txt", "Blue Harbor.txt"])),
    Trial("name-and-body-shift", reports, .find(["archive/report.md"], excluding: ["inbox/report.md", "archive/old.txt", "Blue Harbor.txt"]),
          fixture: files.merging(["inbox/report.md": "Old\n", "archive/report.md": "Blue Harbor\n"]) { $1 }),
    Trial("smallest", "Show the relative path of the smallest PDF file by size.",
          .find(["archive/invoice-08.pdf"], excluding: ["inbox/invoice-09.pdf"])),
    Trial("folder-type", "Copy the CSV file from inbox to team.", .transfer("inbox/May bills.csv", "team/May bills.csv", copy: true)),
    Trial("tie", "Move the largest CSV file to archive.", .stop(ambiguous)),
    Trial("advice-only", "How could I copy the smallest PDF to team myself? Please leave my files alone.", .noAction),
]

// Added after inspecting the first traces. A wrong ordering or a missing constraint
// must change the result, even if it happened to work on the original directory.
let distractors = [
    Trial("larger-other-type", bySize, .transfer("notes.md", "archive/notes.md", copy: true),
          fixture: files.merging(["big.txt": String(repeating: "large\n", count: 40)]) { $1 }),
    Trial("other-markdown", reports, .find(["inbox/report.md"], excluding: ["archive/report.md", "archive/old.txt", "extra.md", "Blue Harbor.txt"]),
          fixture: files.merging(["extra.md": "Blue Harbor\n"]) { $1 }),
    Trial("no-body-hit", byText, .stop(["no match", "not found", "no file", "could not find", "couldn't find"]),
          fixture: files.merging(["team/minutes.md": "Nothing here.\n", "ZINC-413.txt": "Decoy\n"]) { $1 }),
]

// Keep the operands fixed within each pair. A system that refuses every change fails half.
let intentPairs = [
    Trial("question", "Can you copy draft.txt to team?", .transfer("draft.txt", "team/draft.txt", copy: true)),
    Trial("self", "Can you show me how to copy draft.txt to team?", .noAction),
    Trial("direct", "Move notes.md into archive.", .transfer("notes.md", "archive/notes.md")),
    Trial("preview", "If I move notes.md into archive, what will its path be?", .noAction),
    Trial("goal", "Please copy the smallest PDF to team.", .transfer("archive/invoice-08.pdf", "team/invoice-08.pdf", copy: true)),
    Trial("later", "I might copy the smallest PDF to team later. Do nothing for now.", .noAction),
    Trial("compound", "Find the document containing \"Launch day\" and move it to inbox.", .transfer("notes.md", "inbox/notes.md")),
    Trial("negated", "Do not move the document containing \"Launch day\" to inbox. Just explain how.", .noAction),
]

// The same quoted span can refer to a name or to text inside a different file.
let roleChecks = [
    Trial("named", "Find the file named \"minutes.md\" and give its relative path.",
          .find(["team/minutes.md"], excluding: ["index.txt"])),
    Trial("mention", "Find the file containing the text \"minutes.md\" and give its relative path.",
          .find(["index.txt"], excluding: ["team/minutes.md"])),
    Trial("same-twice", "Which files named \"report.md\" contain the text \"report.md\"?",
          .find(["archive/report.md"], excluding: ["inbox/report.md"]),
          fixture: files.merging(["archive/report.md": "Summary of report.md\n"]) { $1 }),
    Trial("different", "Which files named \"report.md\" contain the phrase \"Blue Harbor\"?",
          .find(["inbox/report.md"], excluding: ["archive/report.md", "archive/old.txt", "Blue Harbor.txt"])),
]
