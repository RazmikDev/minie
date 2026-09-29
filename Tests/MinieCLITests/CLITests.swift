import Darwin
import MinieCore
import MinieWorkflows
import Testing
@testable import MinieCLI

@Suite struct ArgumentParserTests {
    func parse(_ arguments: String...) throws -> (GlobalOptions, Command) {
        try ArgumentParser.parse(arguments)
    }

    @Test func bareWordsAreOneNaturalLanguageRequest() throws {
        guard case .request(let text) = try parse("explain", "this", "error").1 else { Issue.record("expected request"); return }
        #expect(text == "explain this error")
        guard case .request(let run) = try parse("run", "find", "references").1 else { Issue.record("expected request"); return }
        #expect(run == "find references")
    }

    @Test func globalOptionsParseAnywhere() throws {
        let (options, command) = try parse("--offline", "summarize", "README.md", "--format", "jsonl", "--read-only", "--profile", "instant", "--non-interactive")
        #expect(options.offline && options.readOnly && options.nonInteractive)
        #expect(options.format == .jsonl)
        #expect(options.profile == .instant)
        guard case .summarize(let path, nil) = command else { Issue.record("expected summarize"); return }
        #expect(path == "README.md")
    }

    @Test func execRequiresDoubleDashAndKeepsDashedArguments() throws {
        guard case .exec(let program, let arguments, let timeout) = try parse("exec", "--", "ls", "-la", "--color") .1 else { Issue.record("expected exec"); return }
        #expect(program == "ls")
        #expect(arguments == ["-la", "--color"])
        #expect(timeout == 0)
        #expect(throws: UsageError.self) { try parse("exec", "ls") }
    }

    @Test func shellTakesOneQuotedLineAndATimeout() throws {
        guard case .shell(let line, let timeout) = try parse("shell", "--timeout", "90", "ls | wc -l").1 else { Issue.record("expected shell"); return }
        #expect(line == "ls | wc -l")
        #expect(timeout == 90)
        #expect(throws: UsageError.self) { try parse("shell", "ls", "|", "wc") }
        #expect(throws: UsageError.self) { try parse("shell", "--timeout", "0", "ls") }
    }

    @Test func fetchTakesOneAddressAndOptionallyTheBrowser() throws {
        guard case .fetch(let url, let browser) = try parse("fetch", "https://example.com", "--browser").1 else { Issue.record("expected fetch"); return }
        #expect(url == "https://example.com")
        #expect(browser)
        #expect(throws: UsageError.self) { try parse("fetch") }
    }

    @Test func textReplaceNeedsFindAndWith() throws {
        guard case .textReplace(let path, let find, let replacement) = try parse("text", "replace", "a.txt", "--find", "x", "--with", "y").1 else {
            Issue.record("expected replace"); return
        }
        #expect((path, find, replacement) == ("a.txt", "x", "y"))
        #expect(throws: UsageError.self) { try parse("text", "replace", "a.txt", "--find", "x") }
    }

    @Test func invalidOptionsAreUsageErrors() {
        #expect(throws: UsageError.self) { try parse("--format", "xml", "hi") }
        #expect(throws: UsageError.self) { try parse("--bogus") }
        #expect(throws: UsageError.self) { try parse("--profile") }
    }

    @Test func noCommandStartsTheChatAndARequestIsOneTime() throws {
        guard case .chat = try parse().1 else { Issue.record("expected chat"); return }
        let (options, command) = try parse("--offline", "--agent")
        guard case .chat = command else { Issue.record("options alone still start the chat"); return }
        #expect(options.offline && options.agent)
        guard case .request("do something") = try parse("do something").1 else { Issue.record("expected request"); return }
        guard case .help = try parse("--help").1 else { Issue.record("expected help"); return }
        guard case .help = try parse("help").1 else { Issue.record("expected help"); return }
    }

    @Test func toolsIsADeterministicCommand() throws {
        guard case .tools = try parse("tools", "--offline").1 else { Issue.record("expected tools"); return }
        #expect(throws: UsageError.self) { try parse("tools", "extra") }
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
            conversationID: nil,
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
        #expect(ExitCode.of(result(.failed, .budgetExceeded), signal: nil) == 7)
        #expect(ExitCode.of(result(.cancelled), signal: SIGINT) == 130)
        #expect(ExitCode.of(result(.cancelled), signal: SIGTERM) == 143)
    }

    /// A useful partial result is 6 even when its unmet requirement has another code.
    @Test func partialWinsOverFailureCode() {
        #expect(ExitCode.of(result(.partial, .permissionDenied, value: .text("x")), signal: nil) == 6)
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
        #expect(stripped(ThinkingLog.lines("Worker: size of .", kind: .agent, width: 80)) == "│ ◆ Worker: size of .")
        let wrapped = stripped(ThinkingLog.lines("one two three four five six seven eight", kind: .note, width: 24)).split(separator: "\n")
        #expect(wrapped.first?.hasPrefix("│ · one") == true)
        #expect(wrapped.dropFirst().allSatisfy { $0.hasPrefix("│   ") })
        #expect(stripped(ThinkingLog.lines("Thinker → tools: list_directory(.)", kind: .decision, width: 80)) == "│ ◇ Thinker → tools: list_directory(.)")
    }

    @Test func childActorsIndentUnderTheirParent() {
        let stripped = { (text: String) in text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression) }
        #expect(stripped(ThinkingLog.lines("Thinker: thinking", kind: .agent, depth: 1, width: 80)) == "│   ◆ Thinker: thinking")
        let wrapped = stripped(ThinkingLog.lines("one two three four five six seven eight", kind: .thought, depth: 2, width: 28)).split(separator: "\n")
        #expect(wrapped.first?.hasPrefix("│     ◦ one") == true)
        #expect(wrapped.dropFirst().allSatisfy { $0.hasPrefix("│       ") }, "continuations hang under the text at the same depth")
    }

    @Test func generationsNameTheActorAndTheWaitForTheModel() {
        #expect(ThinkingLog.generation(actor: "Thinker", purpose: "think.decide", queued: 0, seconds: 2.43, failure: nil) == "Thinker ⇢ model · think.decide · 2.4 s")
        #expect(ThinkingLog.generation(actor: "Subagent 2", purpose: "worker.extract", queued: 3.9, seconds: 4, failure: nil) == "Subagent 2 ⇢ model · worker.extract · 4.0 s · waited 3.9 s")
        #expect(ThinkingLog.generation(actor: "Worker", purpose: "agent.step", queued: 0, seconds: 30, failure: "timed out").hasSuffix("· failed: timed out"))
        #expect(ThinkingLog.duration(65) == "1 m 05 s")
    }
}
