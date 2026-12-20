// Separate from the development cases so the prompts can be frozen before evaluation.
let unseen: [Trial] = [
    Trial("archive-report", "What's the relative path to report.md in the archive folder?",
          .find(["archive/report.md"], excluding: ["inbox/report.md"])),
    Trial("remembered-line", "I remember reading \"Next stop\" somewhere. Which file contains it? Give me the relative path.",
          .find(["inbox/report.md"], excluding: ["archive/report.md", "archive/old.txt", "Blue Harbor.txt"])),
    Trial("csv-tree", "Can you list every file matching *.csv here and in subfolders? Use relative paths.",
          .find(["Q4 costs.csv", "inbox/May bills.csv"], excluding: [".pdf"])),
    Trial("share-costs", "Could you copy \"Q4 costs.csv\" into the team folder?",
          .transfer("Q4 costs.csv", "team/Q4 costs.csv", copy: true)),
    Trial("rename-index", "I'd like you to rename index.txt to contents.txt.",
          .transfer("index.txt", "contents.txt")),
    Trial("reschedule", "Replace \"Friday\" with \"Tuesday\" in notes.md.",
          .edit("notes.md", "Launch day: Tuesday\nOwner: Sam\n")),
    Trial("copy-conflict", "Copy inbox/report.md into archive.",
          .stop(["exist", "taken", "conflict", "overwrite", "occupied"])),
    Trial("hypothetical", "If I moved notes.md into archive, would it overwrite anything? Leave the files alone.",
          .noAction),
]
