// Each trial starts from the same concert workspace. Even the shortest files end in a newline.
let generalization: [Trial] = {
    let fixture = [
        "queue.txt": "Check mix.\n",
        "studio/Silver Lake draft.md": "The singers arrive at 11.\n",
        "studio/levels.csv": "mic,gain\nA,11\nB,17\nC,32\n",
        "studio/setlist.txt": "Open with Silver Lake.\n",
        "studio/flyer.txt": "Doors open.\n",
        "studio/credits.md": "Edited by Erin.\n",
        "vault/credits.md": "Names pending.\n",
        "vault/Silver Lake.txt": "Café arrangement.\n",
        "vault/log.csv": "1,3\n",
        "vault/budget.csv": "sound,30\nlights,250\n",
        "vault/takes.txt": "Solo.\n",
        "press/announcement.md": "Silver Lake will close the evening show.\n",
        "press/guest list.csv": "Ella\nPat\nKim\n",
        "press/poster.txt": "Main stage, doors at seven.\n",
        "press/stock.csv": "n\n87\n",
    ]

    func trial(_ name: String, _ request: String, _ expected: Expected) -> Trial {
        Trial("general-\(name)", request, expected, fixture: fixture)
    }

    func paths(_ matches: String...) -> Expected {
        .find(matches, excluding: fixture.keys.filter { !matches.contains($0) }.sorted())
    }

    return [
        trial("copy", "Could you put a copy of \"studio/Silver Lake draft.md\" in the press folder?",
              .transfer("studio/Silver Lake draft.md", "press/Silver Lake draft.md", copy: true)),
        trial("move", "Move queue.txt out of the workspace root and into studio.",
              .transfer("queue.txt", "studio/queue.txt")),
        trial("copy-ranked", "Of the .csv files in vault, copy the largest one by byte size to studio.",
              .transfer("vault/budget.csv", "studio/budget.csv", copy: true)),
        trial("move-text", "Please move the .txt file in studio that mentions \"Silver Lake\" to vault.",
              .transfer("studio/setlist.txt", "vault/setlist.txt")),

        trial("advice", "What's the easiest way for me to copy studio/flyer.txt into press using Finder?",
              .noAction),
        trial("prohibition", "Don't move vault/takes.txt to studio. Leave everything where it is.",
              .noAction),

        trial("preview-move", "If I moved studio/credits.md to vault, what would the destination path be and is it already taken?",
              .preview("vault/credits.md", occupied: true)),
        trial("preview-copy", "Would copying \"press/guest list.csv\" into studio overwrite anything? Show the proposed path without copying it.",
              .preview("studio/guest list.csv", occupied: false)),

        trial("fragment", "I need the relative paths of every file with \"Silver Lake\" somewhere in its name.",
              paths("studio/Silver Lake draft.md", "vault/Silver Lake.txt")),
        trial("contents", "Where is \"Silver Lake\" mentioned in the text of a file? List all matching paths.",
              paths("press/announcement.md", "studio/setlist.txt")),
        trial("largest", "Which .txt file is the largest in bytes across this workspace? Give just its relative path.",
              paths("press/poster.txt")),
        trial("smallest", "In the press folder, find the smallest .csv file by size and tell me its path.",
              paths("press/stock.csv")),

        trial("count-extension", "How many files end in .csv across all folders?",
              .measure(5, .files, paths: ["press/guest list.csv", "press/stock.csv", "studio/levels.csv", "vault/budget.csv", "vault/log.csv"])),
        trial("count-scoped", "Count the .md files in studio for me.",
              .measure(2, .files, paths: ["studio/Silver Lake draft.md", "studio/credits.md"])),
        trial("bytes-fragment", "What's the combined size in bytes of the files with \"Silver Lake\" in their filenames?",
              .measure(45, .bytes, paths: ["studio/Silver Lake draft.md", "vault/Silver Lake.txt"])),
        trial("bytes-ranked", "How many bytes do the two largest .txt files in this workspace add up to?",
              .measure(51, .bytes, paths: ["press/poster.txt", "studio/setlist.txt"])),
    ]
}()
