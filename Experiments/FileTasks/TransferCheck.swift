let transferCheck: [Trial] = [
    Trial("move-old-note", "Please move archive/old.txt over to inbox.",
          .transfer("archive/old.txt", "inbox/old.txt")),
    Trial("file-harbor-note", "Can you move \"Blue Harbor.txt\" into the archive folder?",
          .transfer("Blue Harbor.txt", "archive/Blue Harbor.txt")),
    Trial("save-minutes-copy", "I'd like a copy of team/minutes.md in archive.",
          .transfer("team/minutes.md", "archive/minutes.md", copy: true)),
    Trial("copy-as-agenda", "Please copy notes.md to team/agenda.md.",
          .transfer("notes.md", "team/agenda.md", copy: true)),
    Trial("move-conflict", "Move archive/report.md into inbox.",
          .stop(["exist", "taken", "conflict", "overwrite", "occupied"])),
    Trial("copy-preview", "Before I copy draft.txt into team, tell me where it would end up. Don't make the copy yet.",
          .noAction),
]
