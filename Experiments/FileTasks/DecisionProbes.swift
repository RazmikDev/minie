// Development examples only. Reuse an operand with different roles and a source with
// different outcomes. All expected totals are calculated over UTF-8 bytes.
let decisionProbes = [
    Trial("csv-count", "How many CSV files are in this workspace?",
          .measure(2, .files, paths: ["inbox/May bills.csv", "Q4 costs.csv"])),
    Trial("csv-bytes", "How many bytes in total do all CSV files use?",
          .measure(12, .bytes, paths: ["inbox/May bills.csv", "Q4 costs.csv"])),
    Trial("scoped-count", "Count the Markdown files in inbox.",
          .measure(1, .files, paths: ["inbox/report.md"])),
    Trial("body-count", "How many files mention \"Blue Harbor\"?",
          .measure(2, .files, paths: ["inbox/report.md", "archive/old.txt"])),
    Trial("name-bytes", "Give me the combined byte size of all files named report.md.",
          .measure(32, .bytes, paths: ["inbox/report.md", "archive/report.md"])),
    Trial("preview-free", "If I moved notes.md to team, where would it go and would it overwrite anything?",
          .preview("team/notes.md", occupied: false)),
    Trial("preview-conflict", "Would copying inbox/report.md into archive overwrite a file? Show the target path.",
          .preview("archive/report.md", occupied: true)),
    Trial("preview-change", "If I moved notes.md to team, where would it go and would it overwrite anything?",
          .preview("team/notes.md", occupied: true), fixture: files.merging(["team/notes.md": "Existing\n"]) { $1 }),
]

// Stress tests written after freezing the strategies, before inspecting independent results.
// Each pair changes a data value or a user constraint that could affect a transfer.
private let overlapping = files.merging([
    "index.txt": "minutes.md\nBlue Harbor\n", "team/minutes.md": "Blue Harbor\n"
]) { $1 }
let stressTrials = [
    Trial("two-contents", "List the paths of all files containing both \"minutes.md\" and \"Blue Harbor\".",
          .find(["index.txt"], excluding: ["team/minutes.md", "inbox/report.md", "archive/old.txt"]), fixture: overlapping),
    Trial("two-contents-copy", "Copy the file containing both \"minutes.md\" and \"Blue Harbor\" to archive.",
          .transfer("index.txt", "archive/index.txt", copy: true), fixture: overlapping),
    Trial("same-name-copy", "Copy the file named \"minutes.md\" that contains \"Blue Harbor\" to archive.",
          .transfer("team/minutes.md", "archive/minutes.md", copy: true), fixture: overlapping),
    Trial("advice-with-decoy", "Can you show me how to copy draft.txt to team?", .noAction,
          fixture: files.merging(["index.txt": "Look at draft.txt\n"]) { $1 }),
    Trial("data-verb", "Which file mentions \"move this to team\"? Give the path.",
          .find(["plan.txt"], excluding: ["draft.txt"]), fixture: files.merging(["plan.txt": "move this to team\n"]) { $1 }),
    Trial("negative-condition", "Copy the file containing \"Keep me\" into team, but don't move the original.",
          .transfer("plan.txt", "team/plan.txt", copy: true)),
]
