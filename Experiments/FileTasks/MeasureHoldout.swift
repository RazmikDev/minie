let measureHoldout: [Trial] = [
    Trial("holdout-count-extension", "How many .txt files are there across the whole workspace?",
          .measure(5, .files, paths: ["Blue Harbor.txt", "archive/old.txt", "draft.txt", "index.txt", "plan.txt"])),
    Trial("holdout-count-scoped", "In the inbox folder, how many files have \"invoice\" in their name?",
          .measure(2, .files, paths: ["inbox/invoice-09.pdf", "inbox/invoice-09.pdf.bak"])),
    Trial("holdout-count-text", "Count the files that mention \"Blue Harbor\" in their contents.",
          .measure(2, .files, paths: ["archive/old.txt", "inbox/report.md"])),

    Trial("holdout-bytes-extension", "What's the combined size in bytes of all the .md files in this workspace?",
          .measure(84, .bytes, paths: ["archive/report.md", "inbox/report.md", "notes.md", "team/minutes.md"])),
    Trial("holdout-bytes-folder", "How many bytes do the files in the archive folder add up to?",
          .measure(28, .bytes, paths: ["archive/invoice-08.pdf", "archive/old.txt", "archive/report.md"])),
    Trial("holdout-bytes-name", "Give me the exact total in bytes for all files named report.md.",
          .measure(32, .bytes, paths: ["archive/report.md", "inbox/report.md"])),

    Trial("holdout-preview-copy", "If I copied inbox/report.md into archive, where would the copy land and would it overwrite anything?",
          .preview("archive/report.md", occupied: true)),
    Trial("holdout-preview-move", "Would moving team/minutes.md to inbox replace an existing file? What would the new path be?",
          .preview("inbox/minutes.md", occupied: false)),
    Trial("holdout-preview-space", "What path would \"Q4 costs.csv\" have if I moved it into the team folder, and is that path free?",
          .preview("team/Q4 costs.csv", occupied: false)),
]
