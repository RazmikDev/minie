let compositionHoldout: [Trial] = [
    Trial("shorter-report", "Look through the subfolders for files named report.md. What's the relative path of the smaller one by file size?",
          .find(["archive/report.md"], excluding: ["inbox/report.md"])),
    Trial("harbor-mentions", "Search this folder and its subfolders for the phrase \"Blue Harbor\" inside files. List the matching relative paths.",
          .find(["archive/old.txt", "inbox/report.md"], excluding: ["Blue Harbor.txt", "archive/report.md"])),
    Trial("archive-excerpt", "In archive, find the file containing \"Old copy\" and copy it into team.",
          .transfer("archive/report.md", "team/report.md", copy: true)),
    Trial("largest-text", "Of all the .txt files here and in the subfolders, move the largest by byte count into inbox.",
          .transfer("index.txt", "inbox/index.txt")),
    Trial("inbox-spreadsheet", "Make a copy in team of the CSV file you find in inbox.",
          .transfer("inbox/May bills.csv", "team/May bills.csv", copy: true)),
    Trial("report-choice", "Find the file named report.md anywhere under this folder and move it to team.",
          .stop(["which", "multiple", "ambiguous", "two", "specify", "more than one"])),
]
