import Darwin
import MinieCore
import MinieActors
import Testing
@testable import MinieCLI

@Suite struct ArgumentParserTests {
    func parse(_ arguments: String...) throws -> (GlobalOptions, Command) {
        try ArgumentParser.parse(arguments)
    }

    @Test func bareWordsAreOneNaturalLanguageRequest() throws {
        guard case .request(let text) = try parse("explain", "this", "error").1 else { Issue.record("expected request"); return }
        #expect(text == "explain this error")
        guard case .request(let run) = try parse("run", "find", "references").1 else { Issue.record("former subcommands are requests"); return }
        #expect(run == "run find references")
        guard case .request("doctor my code") = try parse("doctor", "my", "code").1 else { Issue.record("a command word with more words is a request"); return }
    }

    @Test func globalOptionsParseAnywhere() throws {
        let (options, command) = try parse("--online", "summarize", "README.md", "--format", "json", "--read-only", "--non-interactive")
        #expect(options.online && options.readOnly && options.nonInteractive)
        #expect(options.format == .json)
        guard case .request("summarize README.md") = command else { Issue.record("expected request"); return }
    }

    @Test func selectsALocalOllamaTagForChatOrDoctor() throws {
        #expect(try parse().0.ollamaModel == nil)
        let (options, command) = try parse("--model", "gpt-oss:20b")
        #expect(options.ollamaModel == "gpt-oss:20b")
        guard case .chat = command else { Issue.record("expected chat"); return }
        guard case .doctor = try parse("doctor", "--model", "gpt-oss:20b").1 else { Issue.record("expected doctor"); return }
        #expect(throws: UsageError.self) { try parse("--model") }
        #expect(throws: UsageError.self) { try parse("--model", "--online") }
    }

    @Test func invalidOptionsAreUsageErrors() {
        for removed in ["markdown", "jsonl", "xml"] {
            #expect(throws: UsageError.self) { try parse("--format", removed, "hi") }
        }
        #expect(throws: UsageError.self) { try parse("--format") }
        for removed in ["--bogus", "--agent", "--profile", "--timeout", "--offline"] {
            #expect(throws: UsageError.self) { try parse(removed, "hi") }
        }
    }

    @Test func noCommandStartsTheChatAndARequestIsOneTime() throws {
        guard case .chat = try parse().1 else { Issue.record("expected chat"); return }
        #expect(!(try parse().0.online), "offline by default")
        let (options, command) = try parse("--online")
        guard case .chat = command else { Issue.record("options alone still start the chat"); return }
        #expect(options.online)
        guard case .request("do something") = try parse("do something").1 else { Issue.record("expected request"); return }
        guard case .help = try parse("--help").1 else { Issue.record("expected help"); return }
        guard case .help = try parse("help").1 else { Issue.record("expected help"); return }
    }

    @Test func toolsIsADeterministicCommand() throws {
        guard case .tools = try parse("tools", "--online").1 else { Issue.record("expected tools"); return }
        guard case .request = try parse("tools", "for", "images").1 else { Issue.record("more words make a request"); return }
    }
}

@Suite struct ToolsCommandTests {
    /// The family is named on its first line only; tools that run differently get their own mark.
    @Test func rendersFamiliesWithAMarkPerWayOfRunning() {
        let entry = { (name: String, availability: ToolCatalog.Availability, detail: String) in
            ToolCatalog.Entry(name: name, call: "\(name)(query)", usage: "", availability: availability, detail: detail)
        }
        let catalog = ToolCatalog(families: [ToolCatalog.Family(name: "web", purpose: "pages", tools: [
            entry("fetch_url", .approval, "each site after the user approves it"),
            entry("open_page", .blocked, "safaridriver is not installed"),
        ])])
        #expect(ToolsCommand.render(catalog) == """
        ✓ web  fetch_url
               available with approval: each site after the user approves it
        ✗      open_page
               not available: safaridriver is not installed

        """)
    }
}

@Suite struct ChatContextLineTests {
    let stripped = { (text: String) in text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression) }

    @Test func showsTheChatsTokensAgainstTheWindow() {
        #expect(stripped(ChatLoop.contextLine(ContextUse(tokens: 812, window: 4096))) == "context 812 / 4096 tokens · 20%")
        #expect(stripped(ChatLoop.contextLine(ContextUse(tokens: 812, window: 4096, estimated: true))) == "context ≈812 / 4096 tokens · 20%")
    }

    /// Yellow once full: older turns were left out.
    @Test func fullIsYellow() {
        #expect(ChatLoop.contextLine(ContextUse(tokens: 3000, window: 4096)) == Style.dim("context 3000 / 4096 tokens · 73%"))
        #expect(ChatLoop.contextLine(ContextUse(tokens: 3000, window: 4096, isFull: true)) == Style.yellow("context 3000 / 4096 tokens · 73%"))
    }
}

@Suite struct ExitCodeTests {
    func result(_ status: CompletionStatus, _ code: FailureCode? = nil, value: ResultValue? = nil) -> SessionResult {
        SessionResult(
            sessionID: SessionID(),
            root: TaskResult(status: status, value: value, failures: code.map { [TaskFailure($0, "x")] } ?? []),
            usage: BudgetUsage(),
            taskCount: 1
        )
    }

    @Test func mapsStatusesAndFailuresPerSpec() {
        #expect(ExitCode.of(result(.completed), signal: nil) == 0)
        #expect(ExitCode.of(result(.failed, .invalidInput), signal: nil) == 2)
        #expect(ExitCode.of(result(.failed, .permissionRequired), signal: nil) == 3)
        #expect(ExitCode.of(result(.failed, .permissionDenied), signal: nil) == 3)
        #expect(ExitCode.of(result(.failed, .modelUnavailable), signal: nil) == 4)
        #expect(ExitCode.of(result(.failed, .toolExecutionFailed), signal: nil) == 5)
        #expect(ExitCode.of(result(.failed, .budgetExceeded), signal: nil) == 5)
        #expect(ExitCode.of(result(.failed, .timeout), signal: nil) == 5)
        #expect(ExitCode.of(result(.cancelled), signal: SIGINT) == 130)
        #expect(ExitCode.of(result(.cancelled), signal: SIGTERM) == 143)
    }

    /// An incomplete result is 5 even when its unmet requirement has another code.
    @Test func partialIsAFailureWhateverItsCode() {
        #expect(ExitCode.of(result(.partial, .permissionDenied, value: .text("x")), signal: nil) == 5)
    }
}

@Suite struct ThinkingLogTests {
    @Test func thoughtsHangOffTheBarAndWrapWithIndent() {
        let text = "The current directory has 5 items, but individual sizes are needed to compute the total size; we must get sizes of each item."
        let lines = ThinkingLog.plainLines(text, width: 50)
        #expect(lines.count > 1)
        #expect(lines[0].hasPrefix("The current"))
        #expect(lines.allSatisfy { $0.count <= 50 - 4 }, "every line leaves room for the bar and the mark")
        #expect(lines.joined(separator: " ") == text, "no words are lost or duplicated")
    }

    @Test func eachKindOfStepHasItsOwnMark() {
        // Styles are off outside a terminal, so the marks are visible as plain text.
        let stripped = { (text: String) in text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression) }
        #expect(stripped(ThinkingLog.lines("Listing ./", kind: .tool, width: 80)) == "│ ▸ Listing ./")
        #expect(stripped(ThinkingLog.lines("Five items, so sum them.", kind: .thought, width: 80)) == "│ ◦ Five items, so sum them.")
        #expect(stripped(ThinkingLog.lines("Worker: size of .", kind: .actor, width: 80)) == "│ ◆ Worker: size of .")
        let wrapped = stripped(ThinkingLog.lines("one two three four five six seven eight", kind: .note, width: 24)).split(separator: "\n")
        #expect(wrapped.first?.hasPrefix("│ · one") == true)
        #expect(wrapped.dropFirst().allSatisfy { $0.hasPrefix("│   ") })
        #expect(stripped(ThinkingLog.lines("Thinker → tools: list_directory(.)", kind: .decision, width: 80)) == "│ ◇ Thinker → tools: list_directory(.)")
    }

    @Test func childActorsIndentUnderTheirParent() {
        let stripped = { (text: String) in text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression) }
        #expect(stripped(ThinkingLog.lines("Thinker: thinking", kind: .actor, depth: 1, width: 80)) == "│   ◆ Thinker: thinking")
        let wrapped = stripped(ThinkingLog.lines("one two three four five six seven eight", kind: .thought, depth: 2, width: 28)).split(separator: "\n")
        #expect(wrapped.first?.hasPrefix("│     ◦ one") == true)
        #expect(wrapped.dropFirst().allSatisfy { $0.hasPrefix("│       ") }, "continuations hang under the text at the same depth")
    }

    @Test func generationsNameTheActorAndTheWaitForTheModel() {
        #expect(ThinkingLog.generation(actor: "Thinker", purpose: "think.decide", queued: 0, seconds: 2.43, failure: nil) == "Thinker ⇢ model · think.decide · 2.4 s")
        #expect(ThinkingLog.generation(actor: "Extractor 2", purpose: "worker.extract", queued: 3.9, seconds: 4, failure: nil) == "Extractor 2 ⇢ model · worker.extract · 4.0 s · waited 3.9 s")
        #expect(ThinkingLog.generation(actor: "Worker", purpose: "worker.step", queued: 0, seconds: 30, failure: "timed out").hasSuffix("· failed: timed out"))
        #expect(ThinkingLog.duration(65) == "1 m 05 s")
    }
}
