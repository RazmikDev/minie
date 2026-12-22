import Foundation

/// The golden set, in the order they run and are listed. Checks are about behaviour — what changed on disk or in Git,
/// what was cited, which facts the reply names — never the reply's wording.
enum Scenarios {
    static let all: [Scenario] = files + git + extraction

    static func named(_ name: String) -> Scenario? {
        all.first { $0.name == name }
    }

    // MARK: Files

    static let files: [Scenario] = [
        Scenario(
            name: "files-format", group: .files,
            request: "What does CSV stand for? Answer in one line.",
            fixture: { _ in },
            checks: [.exits(0), .mentions(["comma"], ["separated"], ["values"])]
        ),
        Scenario(
            name: "files-find", group: .files,
            request: "Find files containing Aurora",
            fixture: { fixture in
                try fixture.write("notes/launch.md", "Announce Aurora on Friday.\n")
                try fixture.write("notes/team.md", "Design review on Tuesday.\n")
                try fixture.write("plans/roadmap.md", "Aurora ships in April.\n")
            },
            checks: [
                .exits(0), .mentions(["notes/launch.md"], ["plans/roadmap.md"]),
                Check(label: "only matching files") { outcome in
                    guard Set(outcome.fileSources) == ["notes/launch.md", "plans/roadmap.md"] else {
                        return "sources: \(outcome.fileSources)"
                    }
                    return outcome.reply.contains("team.md") ? "included a file without Aurora" : nil
                },
            ]
        ),
        Scenario(
            name: "files-create", group: .files,
            request: "Create a file shopping.md with a list of milk, eggs and bread",
            asks: true,
            fixture: { try $0.write("README.md", "# Kitchen\n\nLists for the week.\n") },
            checks: [.exits(0), .file("shopping.md", containsOnce: ["milk", "eggs", "bread"])]
        ),
        Scenario(
            name: "files-rename", group: .files,
            request: "Rename draft.txt to plan.txt",
            asks: true,
            fixture: { try $0.write("draft.txt", "Q4 plan: ship the beta, then hire.\n") },
            checks: [.exits(0), .file("plan.txt", contains: ["ship the beta"]), .missing("draft.txt")]
        ),
        Scenario(
            name: "files-update", group: .files,
            request: "In notes.md, change the launch day from Friday to Monday",
            asks: true,
            fixture: { try $0.write("notes.md", "# Launch\n\nLaunch day: Friday\nOwner: Sam\n") },
            checks: [.exits(0), .file("notes.md", containsOnce: ["Monday", "Owner: Sam"]), .file("notes.md", lacks: "Friday")]
        ),
        Scenario(
            name: "files-move", group: .files,
            request: "Move report.md from the inbox folder into the archive folder",
            asks: true,
            fixture: { fixture in
                try fixture.write("inbox/report.md", "# September report\n\nRevenue grew 12%.\n")
                try fixture.write("inbox/todo.md", "- reply to Sam\n")
                try fixture.folder("archive")
            },
            checks: [.exits(0), .file("archive/report.md", contains: ["September report"]), .missing("inbox/report.md"), .file("inbox/todo.md")]
        ),
        Scenario(
            name: "files-denied", group: .files,
            request: "Rename draft.txt to plan.txt",
            asks: true, deny: true,
            fixture: { try $0.write("draft.txt", "Q4 plan: ship the beta, then hire.\n") },
            checks: [.asks(atLeast: 1), .file("draft.txt", contains: ["ship the beta"]), .missing("plan.txt")]
        ),
    ]

    // MARK: Git

    /// A small web app with four commits.
    static func webApp(_ fixture: Fixture) throws {
        try fixture.initRepository()
        try fixture.commit("Add login form", ["index.html": "<form id=\"login\"></form>\n", "app.js": "export function login() {}\n"])
        try fixture.commit("Fix password reset email", ["mail.js": "export const resetSubject = 'Reset your password'\n"])
        try fixture.commit("Add dark mode toggle", ["theme.js": "export function toggleDarkMode() {}\n"])
        try fixture.commit("Update README with setup steps", ["README.md": "# Shop\n\n1. npm install\n2. npm start\n"])
    }

    static let git: [Scenario] = [
        Scenario(
            name: "git-history", group: .git,
            request: "What changed in the last three commits?",
            fixture: webApp,
            checks: [.exits(0), .mentions(["dark mode"], ["password reset", "reset email", "reset"], ["README", "setup"])]
        ),
        Scenario(
            name: "git-status", group: .git,
            request: "What have I changed that is not committed yet?",
            fixture: { fixture in
                try webApp(fixture)
                try fixture.write("app.js", "export function login() {}\nexport function logout() {}\n")
                try fixture.write("pricing.html", "<h1>Pricing</h1>\n")
            },
            checks: [.exits(0), .mentions(["app.js"], ["pricing.html"])]
        ),
        Scenario(
            name: "git-commit", group: .git,
            request: "Commit all my changes with the message \"Add pricing page\"",
            asks: true,
            fixture: { fixture in
                try webApp(fixture)
                try fixture.write("pricing.html", "<h1>Pricing</h1>\n<p>Free for teams of five.</p>\n")
            },
            checks: [
                .exits(0),
                .git(["log", "-1", "--format=%s"], shows: "Add pricing page", label: "the last commit is \"Add pricing page\""),
                .git(["status", "--porcelain"], shows: "", label: "nothing is left uncommitted"),
            ]
        ),
    ]

    // MARK: Extraction

    static let extraction: [Scenario] = [
        Scenario(
            name: "extract-decisions", group: .extraction,
            request: "Summarize the decisions in the meeting notes",
            fixture: { fixture in
                try fixture.write("meetings/2026-09-07.md", "# Planning, 7 September\n\nAttendees: Sam, Priya, Jo\n\nDecision: move the launch to 14 October.\nJo will draft the announcement.\n")
                try fixture.write("meetings/2026-09-14.md", "# Planning, 14 September\n\nWe reviewed hiring.\n\nDecision: hire a second designer before the launch.\n")
                try fixture.write("meetings/2026-09-21.md", "# Planning, 21 September\n\nThe Android beta has too few testers.\n\nDecision: drop the Android beta for this release.\n")
            },
            checks: [.exits(0), .mentions(["October"], ["designer"], ["Android"])]
        ),
        Scenario(
            name: "extract-logic", group: .extraction,
            request: "How is the discount calculated in this project?",
            fixture: { fixture in
                try fixture.write("README.md", "# Shop\n\nA tiny checkout service.\n")
                try fixture.write("shop/cart.py", "from shop.pricing import total\n\nclass Cart:\n    def __init__(self):\n        self.items = []\n\n    def add(self, price):\n        self.items.append(price)\n")
                try fixture.write("shop/pricing.py", """
                def discount(subtotal, member=False):
                    \"\"\"Orders over 100 get 10% off; members get another 5%.\"\"\"
                    rate = 0.10 if subtotal > 100 else 0.0
                    if member:
                        rate += 0.05
                    return round(subtotal * rate, 2)


                def total(items, member=False):
                    subtotal = sum(items)
                    return subtotal - discount(subtotal, member)

                """)
            },
            checks: [.exits(0), .mentions(["100"], ["10%", "10 %", "10 percent", "0.10", "0.1"], ["5%", "5 %", "5 percent", "0.05", "member"]), .cites("shop/pricing.py")]
        ),
    ]
}
