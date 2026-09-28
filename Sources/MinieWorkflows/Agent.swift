import Foundation
import MinieCore
import MinieTools

/// Reason–Act agent (spec §7.3, §12). Each round the model writes a short, user-visible thought and either
/// answers or proposes up to three independent tool calls. The calls run in parallel through the dispatcher
/// (permission, budget, concurrency and cancellation gates); their bounded observations feed the next round.
/// The final answer is a separate streamed generation grounded in all observations.
///
/// Tools read files, Git and system facts; file changes (create, folder, move, copy, replace text) and
/// `run_command` happen only after the user approves that exact change, and never in read-only mode (commands
/// also never offline). Untrusted tool output can at most cause another
/// permission-checked call. Before the first round, deterministic grounding (current-folder listing, search for
/// names the request spells out, the definition site) gives the small model real names to work with.
enum Agent {
    enum Action: String, CaseIterable, Sendable {
        case listDirectory = "list_directory"
        case readFile = "read_file"
        case searchNames = "search_file_names"
        case searchContents = "search_file_contents"
        case fileInfo = "file_info"
        case gitStatus = "git_status"
        case gitDiff = "git_diff"
        case gitLog = "git_log"
        case currentTime = "current_time"
        case resolveDates = "resolve_dates"
        case computerInfo = "computer_info"
        case localeInfo = "locale_info"
        case runCommand = "run_command"
        case createFile = "create_file"
        case createFolder = "create_folder"
        case moveItem = "move"
        case copyItem = "copy"
        case replaceText = "replace_text"

        /// Changes something (or may, for commands). Rounds containing one run their calls one at a time, in order.
        var isMutating: Bool {
            switch self {
            case .runCommand, .createFile, .createFolder, .moveItem, .copyItem, .replaceText: true
            default: false
            }
        }

        /// Whether `path` is meaningful (and must be resolved and permission-checked).
        var takesPath: Bool {
            switch self {
            case .currentTime, .resolveDates, .computerInfo, .localeInfo: false
            default: true
            }
        }
    }

    struct Step: Hashable, Sendable {
        var action: Action
        var path: String
        var query: String
        /// Program and arguments, for `run_command` only.
        var command: [String] = []
        /// Target for move/copy.
        var destination: String = ""
        /// New file content (create_file) or replacement text (replace_text).
        var content: String = ""

        var signature: String {
            switch action {
            case .runCommand:
                return "run_command(\(path), \(command.map(\.debugDescription).joined(separator: " ")))"
            case .moveItem, .copyItem:
                return "\(action.rawValue)(\(path) → \(destination))"
            case .createFile:
                return "create_file(\(path), \(content.utf8.count) bytes)"
            case .replaceText:
                return "replace_text(\(path), \(query.debugDescription) → \(content.debugDescription))"
            default:
                break
            }
            let target = action.takesPath ? path : ""
            let arguments = [target, query.isEmpty ? "" : query.debugDescription].filter { !$0.isEmpty }.joined(separator: ", ")
            return "\(action.rawValue)(\(arguments))"
        }
    }

    struct Observation {
        var step: Step
        var text: String
        /// The model's thought for the round that produced this observation, if any.
        var thought: String?
        /// Facts an extraction subagent kept from a large output; `text` then holds their record lines.
        var facts: [Finding]? = nil
        /// Default source for facts from this observation (a path or tool name).
        var source: String? = nil
        var failed = false
        /// Failed for lack of permission: the answer is then partial (spec §18.1). Other problems are reported only.
        var blocked = false
        /// Name shown instead of the step signature (subtask results).
        var label: String? = nil
        /// Changes and problems reported by a sub-worker.
        var changes: [String] = []
        var problems: [String] = []
        /// Deterministic orientation the harness gathered (the current-folder listing): it grounds the model's
        /// paths but is not an answer, so it stays out of the report unless nothing else was found.
        var grounding = false

        var name: String { label ?? step.signature }
    }

    /// What the worker hands back: the compact report plus provenance for the session result.
    struct WorkOutcome {
        var report: WorkReport
        var sources: [SourceReference]
        var warnings: [TaskWarning]
    }

    /// Outputs larger than this go to an extraction subagent (when the budget allows).
    static let condenseThreshold = 1_200

    struct Decision {
        var thought: String
        var calls: [Step]
        /// Self-contained subtasks the model wants handed to fresh workers (action `split`).
        var subtasks: [String] = []
        /// The model chose `answer`: the thought is its conclusion.
        var isAnswer = false
    }

    static let maxRounds = 5
    static let maxParallelCalls = 3

    /// File-changing tools: offered (and described) only when the user asked for a change. Commands stay
    /// available in both modes because questions ("which Swift version is installed?") may need them.
    static let changeActions: [Action] = [.createFile, .createFolder, .moveItem, .copyItem, .replaceText]

    /// The decision schema. The read-only variant omits the change tools and their fields, which saves schema
    /// tokens on every round and removes the "offered but forbidden" contradiction for the small model.
    static func decisionSchema(mayChange: Bool) -> StructuredSchema {
        mayChange ? fullDecisionSchema : readOnlyDecisionSchema
    }

    static let fullDecisionSchema = makeDecisionSchema(mayChange: true)
    static let readOnlyDecisionSchema = makeDecisionSchema(mayChange: false)

    static func makeDecisionSchema(mayChange: Bool) -> StructuredSchema {
        let tools = Action.allCases.filter { mayChange || !changeActions.contains($0) }.map(\.rawValue)
        var call: [StructuredSchema.Property] = [
            .init("tool", .string(choices: tools), description: "Tool to run."),
            .init("path", .string(), description: "File or folder path (. is the current folder, ~ the home folder). Empty for tools without a path."),
            .init("query", .string(), description: "Search text, date phrase, 'staged' for git_diff, or 'from line N' to continue a truncated read_file. Empty if not needed."),
            .init("command", .array(of: .string(), maxItems: 12), description: "For run_command only: the program and its arguments as separate items, e.g. [\"swift\", \"--version\"]. Empty otherwise."),
        ]
        if mayChange {
            call += [
                .init("destination", .string(), description: "For move and copy only: the new path. Empty otherwise."),
                .init("content", .string(), description: "For create_file: the full file text, or empty to write it in a separate step. For replace_text: the replacement text. Empty otherwise."),
            ]
        }
        return .object(name: "AgentStep", description: "Reasoning and the next action.", properties: [
            .init("thought", .string(), description: "One short sentence: what is known so far and what to do next. When answering, state the answer itself."),
            .init("action", .string(choices: ["call_tools", "split", "answer"]), description: "call_tools to gather more information, split to hand independent parts to fresh workers, answer when enough is known."),
            .init("calls", .array(of: .object(name: "ToolCall", properties: call), description: "Independent tool calls to run now, in parallel. Empty when answering.", maxItems: maxParallelCalls)),
            .init("subtasks", .array(of: .string(), maxItems: maxSubtasks), description: "For split only: up to 3 self-contained subtasks. Empty otherwise."),
        ])
    }

    static let maxSubtasks = 3
    /// The harness plans subtasks once the scratchpad passes this share of its budget.
    static let pressureRatio = 0.7

    /// Standard user folders a request may name ("my Downloads folder").
    static let knownFolders = ["Downloads", "Desktop", "Documents", "Pictures", "Music", "Movies", "Public", "Library"]

    static func knownFolder(in request: String) -> String? {
        let words = Set(request.split(whereSeparator: { !$0.isLetter }).map { $0.lowercased() })
        return knownFolders.first { words.contains($0.lowercased()) }.map { "~/\($0)" }
    }

    static let stepSchema = StructuredSchema.object(name: "FileStep", description: "The single next step.", properties: [
        .init("action", .string(choices: Action.allCases.map(\.rawValue)), description: "Which tool to use next, or answer when enough is known."),
        .init("path", .string(), description: "File or folder path. Use ~ for the home folder and . for the current folder. Empty for answer."),
        .init("query", .string(), description: "Text to search for, only for search actions. Empty otherwise."),
    ])

    // MARK: Report shaping

    /// Whether the goal asks about a folder's contents, so the orientation listing belongs in the report.
    static let listingTerms: Set<String> = ["list", "listing", "folder", "folders", "directory", "directories", "contents", "inside", "contains", "items", "everything"]

    static func asksForListing(_ goal: String) -> Bool {
        goal.lowercased().split(whereSeparator: { !$0.isLetter }).contains { listingTerms.contains(String($0)) }
    }

    // MARK: Loop

    /// The worker loop. Its context is only `request` (never the conversation): deterministic grounding, then
    /// reason–act rounds whose large outputs are condensed by extraction subagents in their own contexts.
    static func work(_ context: TaskContext, request: WorkRequest) async throws -> WorkOutcome {
        let contextTokens = await context.model?.contextSize() ?? 4096
        // The scratchpad (observations) shares roughly 40 % of the context window across all rounds.
        let observationBudget = TokenEstimate.bytes(forTokens: contextTokens * 2 / 5)
        // An extraction subagent can read about half of its own fresh context window.
        let extractCapacity = TokenEstimate.bytes(forTokens: contextTokens / 2)
        let workingDirectory = context.workingDirectory
        let goal = request.goal

        var observations: [Observation] = []
        var sources: [SourceReference] = []
        var warnings: [TaskWarning] = []
        var seen = Set<String>()

        func record(_ step: Step, _ result: Result<(String, [SourceReference]), TaskFailure>, thought: String? = nil) {
            switch result {
            case .success(let (text, stepSources)):
                observations.append(Observation(step: step, text: text, thought: thought, source: sourceLabel(step, stepSources, workingDirectory: workingDirectory)))
                sources += stepSources
            case .failure(let failure):
                let blocked = failure.code == .permissionRequired || failure.code == .permissionDenied
                observations.append(Observation(step: step, text: "Not available: \(failure.message)", thought: thought, failed: true, blocked: blocked))
                warnings.append(TaskWarning(failure.code.rawValue, failure.message))
            }
        }
        func attempt(_ step: Step, limit: Int) async -> Result<(String, [SourceReference]), TaskFailure> {
            do { return .success(try await perform(step, context: context, limit: limit, workingDirectory: workingDirectory)) }
            catch let failure as TaskFailure { return .failure(failure) }
            catch { return .failure(TaskFailure(.toolExecutionFailed, "\(step.signature) was cancelled or failed.")) }
        }
        /// Raw size to fetch: what subagents can condense (several windows when the budget allows recursive
        /// extraction), otherwise what the scratchpad itself can hold.
        func rawLimit(_ share: Int) async -> Int {
            guard await canCondense(context, count: 1) else { return share }
            return max(share, extractCapacity * (await recursionWindows(context)))
        }
        /// Independent calls run concurrently; the dispatcher serializes approvals and enforces slot limits.
        func runInParallel(_ calls: [Step], share: Int) async -> [Result<(String, [SourceReference]), TaskFailure>] {
            await withTaskGroup(of: (Int, Result<(String, [SourceReference]), TaskFailure>).self) { group in
                for (index, call) in calls.enumerated() {
                    group.addTask { (index, await attempt(call, limit: share)) }
                }
                var collected: [(Int, Result<(String, [SourceReference]), TaskFailure>)] = []
                for await outcome in group { collected.append(outcome) }
                return collected.sorted { $0.0 < $1.0 }.map(\.1)
            }
        }

        // Quick lookup: the thinker already chose the calls. Run them once in parallel, condense, report. No
        // grounding and no reasoning rounds; the chat agent (or the headless display) makes the answer.
        if request.mode == .quick {
            let calls = Array(request.calls.compactMap(Step.init(quick:)).filter { seen.insert($0.signature).inserted }.prefix(maxParallelCalls))
            guard !calls.isEmpty else {
                return WorkOutcome(report: WorkReport(status: .failed, problems: ["The quick lookup named no usable read-only tool."]), sources: [], warnings: [])
            }
            let share = await rawLimit(max(400, observationBudget / calls.count))
            await context.progress(calls.count == 1 ? progressMessage(calls[0]) : "Running \(calls.count) tools in parallel: " + calls.map(\.signature).joined(separator: ", "), kind: .tool)
            let outcomes = await runInParallel(calls, share: share)
            try Task.checkCancellation()
            for (call, outcome) in zip(calls, outcomes) { record(call, outcome) }
            await condense(&observations, warnings: &warnings, goal: goal, context: context, extractCapacity: extractCapacity)
            return WorkOutcome(report: makeReport(observations, conclusion: nil, keepGrounding: true), sources: dedupe(sources), warnings: warnings)
        }

        // Deterministic first observation: the small model invents paths far less when it sees real names.
        let orientation = Step(action: .listDirectory, path: knownFolder(in: goal) ?? ".", query: "")
        record(orientation, await attempt(orientation, limit: min(1_500, observationBudget / 4)))
        observations[observations.count - 1].grounding = true
        seen.insert(orientation.signature)

        // Deterministic pre-search for names the goal spells out ("Dispatcher", "Package.swift").
        var definition: Definition?
        var fileNameMatched = false
        for term in SearchTerms.extract(goal).prefix(3) {
            // A term naming an entry of the current folder ("Documentation") is covered by listing, not searching.
            var isFolder: ObjCBool = false
            if !term.isFileName, FileManager.default.fileExists(atPath: (workingDirectory as NSString).appendingPathComponent(term.text), isDirectory: &isFolder) {
                let listing = Step(action: .listDirectory, path: "./" + term.text, query: "")
                if isFolder.boolValue, seen.insert(listing.signature).inserted {
                    await context.progress(progressMessage(listing), kind: .tool)
                    let result = await attempt(listing, limit: 1_500)
                    if case .success = result { record(listing, result) }
                }
                continue
            }
            let step = Step(action: term.isFileName ? .searchNames : .searchContents, path: ".", query: term.text)
            guard seen.insert(step.signature).inserted else { continue }
            let used = observations.reduce(0) { $0 + $1.text.utf8.count }
            await context.progress(progressMessage(step), kind: .tool)
            if let (text, stepSources, matched, found) = try? await preSearch(step, context: context, limit: min(2_500, (observationBudget - used) / 2), workingDirectory: workingDirectory) {
                fileNameMatched = fileNameMatched || (matched && term.isFileName)
                definition = definition ?? found
                record(step, .success((text, stepSources)))
            }
        }
        // Routed only by an identifier: continue only if this folder defines it (or has the named file).
        // Mere mentions ("What is SwiftUI?" with SwiftUI in the docs) are answered by the chat agent alone.
        if request.requireMatches, definition == nil, !fileNameMatched {
            return WorkOutcome(report: WorkReport(status: .notApplicable), sources: [], warnings: [])
        }

        // Read the definition site: questions like "what tables does SQLiteStore create" need its body.
        if let definition {
            let step = Step(action: .readFile, path: definition.path, query: "")
            let used = observations.reduce(0) { $0 + $1.text.utf8.count }
            let limit = await rawLimit((observationBudget - used) * 2 / 3)
            if limit > 800 {
                await context.progress("Reading \((definition.path as NSString).lastPathComponent) from line \(definition.line)", kind: .tool)
                if let outcome = try? await context.invoke(ReadFileTool(), .init(path: definition.path, startLine: max(1, definition.line - 3), maxBytes: limit)) {
                    record(step, .success((clip(renderRead(outcome.value), limit), outcome.sources)))
                    seen.insert(step.signature)
                }
            }
        }
        await condense(&observations, warnings: &warnings, goal: goal, context: context, extractCapacity: extractCapacity)

        // Reason–act rounds. One generation stays reserved for the chat agent's reply.
        var planned = false
        var conclusion: String?
        func stop(_ reason: String) { warnings.append(TaskWarning("agentStopped", "Stopped gathering information early: \(reason)")) }
        for _ in 0 ..< maxRounds {
            guard await context.remainingBudget().generations >= 2 else { break }
            let used = observations.reduce(0) { $0 + $1.text.utf8.count }

            // Context monitor: when working memory runs short, plan the unresolved rest as subtasks for fresh
            // workers instead of squeezing more into this context (once per worker).
            if !planned, Double(used) > Double(observationBudget) * pressureRatio, await canSplit(context, count: 1) {
                planned = true
                await context.progress("Working memory \(used * 100 / max(1, observationBudget))% full; planning subtasks", kind: .agent)
                let known = makeReport(observations, conclusion: nil, keepGrounding: true).rendered(limit: 1_200).split(separator: "\n").map(String.init)
                if let raw = try? await context.generateStructured(Prompts.plan(request, known: known), schema: planSchema) {
                    let subtasks = (raw["subtasks"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !$0.isEmpty }
                    if !subtasks.isEmpty {
                        // The detailed observations are now represented by their compact facts.
                        observations = observations.map { observation in
                            var compacted = observation
                            if compacted.label == nil, !compacted.failed { compacted.text = clip(compacted.text, 300) }
                            return compacted
                        }
                        observations += await runSubtasks(Array(subtasks.prefix(maxSubtasks)), parent: request, context: context)
                        continue
                    }
                }
            }

            compact(&observations, budget: observationBudget)
            let remaining = observationBudget - observations.reduce(0) { $0 + $1.text.utf8.count }
            guard remaining > 400 else { stop("working memory is full."); break }

            let splittable = await canSplit(context, count: 1)
            let raw: JSONValue
            do {
                raw = try await context.generateStructured(
                    Prompts.agentStep(request, workingDirectory: workingDirectory, scratchpad: scratchpad(observations), canSplit: splittable, constants: context.constants),
                    schema: decisionSchema(mayChange: request.mayChange)
                )
            } catch let failure as TaskFailure where failure.code == .invalidStructuredOutput || failure.code == .budgetExceeded {
                stop(failure.message)
                break
            }
            guard let decision = parseDecision(raw) else { stop("the model's next step could not be understood."); break }
            if decision.isAnswer {
                // The model's conclusion is the one place the evidence is weighed together; keep it for the reply.
                if !decision.thought.isEmpty {
                    await context.progress(decision.thought, kind: .thought)
                    conclusion = decision.thought
                }
                break
            }
            if !decision.subtasks.isEmpty {
                guard splittable, await canSplit(context, count: decision.subtasks.count) else { stop("the budget does not allow more subtasks."); break }
                if !decision.thought.isEmpty { await context.progress(decision.thought, kind: .thought) }
                observations += await runSubtasks(decision.subtasks, parent: request, context: context)
                continue
            }
            var calls = Array(decision.calls.filter { seen.insert($0.signature).inserted }.prefix(maxParallelCalls))
            guard !calls.isEmpty else {
                stop(decision.calls.isEmpty ? "the model proposed no tool call." : "the model repeated a call that was already made.")
                break
            }

            if !decision.thought.isEmpty { await context.progress(decision.thought, kind: .thought) }
            let share = await rawLimit(max(400, remaining / calls.count))
            let outcomes: [Result<(String, [SourceReference]), TaskFailure>]
            if calls.contains(where: { $0.action.isMutating }) {
                // Changes run one at a time in the order given ("create folder, then write into it").
                var ordered: [Result<(String, [SourceReference]), TaskFailure>] = []
                for index in calls.indices {
                    if calls[index].action == .createFile, calls[index].content.isEmpty {
                        // File text is written in its own generation: it gets a full output budget instead of
                        // squeezing into the decision, and the user approves exactly the text that was written.
                        switch await writeContent(for: calls[index], request: request, observations: observations, context: context) {
                        case .success(let content): calls[index].content = content
                        case .failure(let failure): ordered.append(.failure(failure)); continue
                        }
                    }
                    await context.progress(progressMessage(calls[index]), kind: .tool)
                    ordered.append(await attempt(calls[index], limit: share))
                }
                outcomes = ordered
            } else {
                await context.progress(calls.count == 1 ? progressMessage(calls[0]) : "Running \(calls.count) tools in parallel: " + calls.map(\.signature).joined(separator: ", "), kind: .tool)
                outcomes = await runInParallel(calls, share: share)
            }
            try Task.checkCancellation()
            for (index, (call, outcome)) in zip(calls, outcomes).enumerated() {
                record(call, outcome, thought: index == 0 ? decision.thought : nil)
            }
            await condense(&observations, warnings: &warnings, goal: goal, context: context, extractCapacity: extractCapacity)
        }

        let report = makeReport(observations, conclusion: conclusion, keepGrounding: asksForListing(goal))
        return WorkOutcome(report: report, sources: dedupe(sources), warnings: warnings)
    }

    /// Generates the text of a file the model decided to create without supplying its content.
    static func writeContent(for step: Step, request: WorkRequest, observations: [Observation], context: TaskContext) async -> Result<String, TaskFailure> {
        // One generation for the text and one for the chat agent's reply must remain.
        guard await context.remainingBudget().generations >= 2 else {
            return .failure(TaskFailure(.budgetExceeded, "Not enough budget left to write the content of \(step.path)."))
        }
        await context.progress("Writing the content of \(step.path)", kind: .tool)
        do {
            let known = makeReport(observations, conclusion: nil, keepGrounding: true).rendered(limit: 1_500).split(separator: "\n").map(String.init)
            let text = try await context.generateText(Prompts.fileContent(request, path: step.path, known: known))
            let content = Prompts.stripCodeFence(text)
            guard !content.isEmpty else { return .failure(TaskFailure(.invalidStructuredOutput, "The model wrote no content for \(step.path).")) }
            return .success(content)
        } catch let failure as TaskFailure {
            return .failure(failure)
        } catch {
            return .failure(TaskFailure(.toolExecutionFailed, "Writing the content of \(step.path) was cancelled or failed."))
        }
    }

    // MARK: Subagents

    static let planSchema = StructuredSchema.object(name: "Plan", properties: [
        .init("subtasks", .array(of: .string(), maxItems: maxSubtasks), description: "Self-contained subtasks still to do; empty if none."),
    ])

    /// Sub-workers need a level for themselves and one for their extractors, and about two generations each.
    static func canSplit(_ context: TaskContext, count: Int) async -> Bool {
        guard context.task.depth + 2 <= context.policy.budget.maxDepth else { return false }
        let left = await context.remainingBudget()
        return left.generations - count * 2 >= 2 && left.tasks >= count * 2
    }

    /// Queues subtasks as child workers (fresh contexts, run concurrently by the dispatcher) and turns each
    /// `WorkReport` into one compact observation.
    static func runSubtasks(_ subtasks: [String], parent: WorkRequest, context: TaskContext) async -> [Observation] {
        let requests = subtasks.map { WorkRequest(goal: $0, context: ["part of: \(parent.goal.singleLine)"], mayChange: parent.mayChange) }
        await context.progress("Queued \(requests.count) subtask\(requests.count == 1 ? "" : "s") for fresh workers", kind: .agent)
        let specs = requests.enumerated().map { index, request in
            TaskSpec(key: "sub\(index)", kind: WorkflowKind.worker, title: "Subtask: \(request.goal.singleLine)", input: (try? JSONValue.encode(request)) ?? .null)
        }
        let results = (try? await context.runChildren(specs)) ?? [:]
        return requests.enumerated().map { index, request in
            let label = "subtask(\(request.goal.singleLine))"
            guard case .structured(let value)? = results["sub\(index)"]?.value, let report = try? value.decode(WorkReport.self) else {
                return Observation(step: Step(action: .listDirectory, path: ".", query: ""), text: "Not available: the subtask did not finish.", failed: true, label: label)
            }
            return Observation(
                step: Step(action: .listDirectory, path: ".", query: ""),
                text: report.rendered(limit: 1_000),
                facts: report.findings,
                blocked: report.status == .partial,
                label: label,
                changes: report.changes,
                problems: report.problems
            )
        }
    }

    /// How many extractor windows one large output may span: several when the budget can pay for an extractor
    /// splitting it across child extractors, else one.
    static func recursionWindows(_ context: TaskContext) async -> Int {
        let left = await context.remainingBudget()
        let depthLeft = context.task.depth + 2 <= context.policy.budget.maxDepth
        return depthLeft && left.generations >= ExtractHandler.maxChunks + 4 && left.tasks >= ExtractHandler.maxChunks + 2 ? ExtractHandler.maxChunks : 1
    }

    /// Whether `count` extraction subagents fit the session budget while keeping a decision and the reply.
    static func canCondense(_ context: TaskContext, count: Int) async -> Bool {
        let left = await context.remainingBudget()
        return left.generations - count >= 2 && left.tasks >= count
    }

    /// Hands each large, not yet condensed output to its own extraction subagent (child tasks, run concurrently,
    /// each with a fresh context) and replaces it in the scratchpad with the facts that came back.
    static func condense(_ observations: inout [Observation], warnings: inout [TaskWarning], goal: String, context: TaskContext, extractCapacity: Int) async {
        let pending = observations.indices.filter { observations[$0].facts == nil && observations[$0].label == nil && !observations[$0].failed && observations[$0].text.utf8.count > condenseThreshold }
        guard !pending.isEmpty else { return }
        var affordable: [Int] = []
        for index in pending where await canCondense(context, count: affordable.count + 1) {
            affordable.append(index)
        }
        guard !affordable.isEmpty else { return }
        let windows = await recursionWindows(context)
        let specs = affordable.map { index -> TaskSpec in
            let observation = observations[index]
            let message = ExtractRequest(
                goal: goal,
                label: observation.name,
                source: observation.source ?? observation.name,
                text: clip(observation.text, extractCapacity * windows)
            )
            return TaskSpec(key: "extract\(index)", kind: WorkflowKind.extract, title: "Condense \(observation.name)", input: (try? JSONValue.encode(message)) ?? .null)
        }
        await context.progress(affordable.count == 1
            ? "Subagent condensing \(observations[affordable[0]].name) (\(observations[affordable[0]].text.utf8.count / 1024 + 1) KB)"
            : "\(affordable.count) subagents condensing large results in parallel", kind: .agent)
        let results = (try? await context.runChildren(specs)) ?? [:]
        for index in affordable {
            let original = observations[index].text.utf8.count
            let name = observations[index].name
            guard let result = results["extract\(index)"], result.status == .completed,
                  case .structured(let value)? = result.value, let extract = try? value.decode(Extract.self) else {
                // A failed extraction is not silent: the beginning of the text stays as a raw finding and the
                // reply can say what could not be read.
                let reason = results["extract\(index)"]?.failures.first?.message ?? "the extraction subagent did not finish"
                warnings.append(TaskWarning("extractionFailed", "\(name) could not be condensed (\(reason)); only its beginning was kept."))
                observations[index].facts = []
                observations[index].text = "[a subagent could not condense \(original) bytes; beginning kept]\n" + clip(observations[index].text, 600)
                continue
            }
            observations[index].facts = extract.facts
            // A small extractor produces false "nothing relevant" verdicts; a short raw head lets the worker and
            // the reply judge for themselves instead of losing the file entirely.
            observations[index].text = extract.facts.isEmpty
                ? "[subagent: nothing relevant to the goal in \(original) bytes; beginning kept]\n" + clip(observations[index].text, 300)
                : "[condensed by a subagent from \(original) bytes]\n" + extract.facts.map(\.rendered).joined(separator: "\n")
        }
    }

    /// Builds the worker's report deterministically from the scratchpad: condensed facts as they are, small raw
    /// outputs as one clipped finding, changes and problems as their own records.
    static func makeReport(_ observations: [Observation], conclusion: String?, keepGrounding: Bool) -> WorkReport {
        // Distilled facts (subagents, sub-workers) rank before raw clipped outputs, so a bounded rendering or
        // the chat agent's memory keeps what was actually found rather than the orientation listing.
        var distilled: [Finding] = []
        var findings: [Finding] = []
        var grounding: [Finding] = []
        var changes: [String] = []
        var commands: [String] = []
        var problems: [String] = []
        for observation in observations {
            changes += observation.changes
            problems += observation.problems
            if observation.failed {
                problems.append("\(observation.name): \(observation.text.replacingOccurrences(of: "Not available: ", with: ""))")
                continue
            }
            if observation.label != nil {
                distilled += observation.facts ?? []
                continue
            }
            if observation.step.action.isMutating, observation.step.action != .runCommand {
                changes.append(observation.text.singleLine)
                continue
            }
            if observation.step.action == .runCommand {
                // "$ program args   (in folder, exit status N)": the command and how it ended, not a file change.
                let header = observation.text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? observation.step.command.joined(separator: " ")
                commands.append(header.hasPrefix("$ ") ? String(header.dropFirst(2)) : header)
            }
            if let facts = observation.facts, !facts.isEmpty {
                // Facts from reading content outrank facts condensed from search hits and listings.
                switch observation.step.action {
                case .readFile, .runCommand, .gitDiff, .gitLog: distilled = facts + distilled
                default: distilled += facts
                }
            } else {
                // Raw outputs below the condense threshold are kept whole: clipping shorter than that threshold
                // silently dropped the end of medium-sized files.
                let finding = Finding("\(observation.name) → \(clip(observation.text, condenseThreshold))", source: observation.source)
                if observation.grounding { grounding.append(finding) } else { findings.append(finding) }
            }
        }
        findings = distilled + findings
        if keepGrounding || (findings.isEmpty && changes.isEmpty && commands.isEmpty) { findings += grounding }
        let blocked = observations.contains { $0.blocked }
        let empty = findings.isEmpty && changes.isEmpty && commands.isEmpty && (conclusion ?? "").isEmpty
        let status: WorkReport.Status = blocked ? .partial : (empty ? .failed : .done)
        return WorkReport(status: status, conclusion: conclusion, findings: findings, changes: changes, commands: commands, problems: problems)
    }

    /// Source a fact defaults to: the file or folder the call touched (relative to the current folder, to save
    /// tokens), else the tool name. Line numbers come from the extractor, not the read range.
    static func sourceLabel(_ step: Step, _ sources: [SourceReference], workingDirectory: String) -> String {
        if let file = sources.first(where: { $0.kind == .file || $0.kind == .git }) {
            return relative(file.identity, to: workingDirectory)
        }
        return step.action.rawValue
    }

    static func relative(_ path: String, to base: String) -> String {
        let root = FileSystemPaths.canonical(base)
        if path == root { return "." }
        return path.hasPrefix(root + "/") ? "./" + path.dropFirst(root.count + 1) : path
    }

    /// Read output with real line numbers, so subagents and answers can cite `file:Lnn`.
    static func renderRead(_ file: ReadFileTool.Output) -> String {
        var text = file.path
        if let lines = file.lines { text += " (lines \(lines.lowerBound)-\(lines.upperBound) of \(file.totalLines))" }
        let first = file.lines?.lowerBound ?? 1
        let numbered = file.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { "\(first + $0.offset)| \($0.element)" }
        text += ":\n" + numbered.joined(separator: "\n")
        if file.truncated {
            // Bounded continuation (spec §13.1): the model can ask for the rest instead of hitting a dead end.
            let next = file.lines.map { $0.upperBound + 1 }
            text += next.map { "\n[truncated; to continue call read_file again with query \"from line \($0)\"]" } ?? "\n[truncated]"
        }
        return text
    }

    /// A line number in a `read_file` query ("from line 120", "120").
    static func startLine(in query: String) -> Int? {
        guard let match = query.range(of: #"\d+"#, options: .regularExpression), let line = Int(query[match]), line > 1 else { return nil }
        return line
    }

    /// Pre-search collects many matches, ranks definitions first, then clips, so the relevant place survives.
    struct Definition {
        var path: String
        var line: Int
    }

    static func preSearch(_ step: Step, context: TaskContext, limit: Int, workingDirectory: String) async throws -> (String, [SourceReference], Bool, Definition?) {
        let root = FileSystemPaths.canonical(step.path, relativeTo: workingDirectory)
        let mode: SearchFilesTool.Mode = step.action == .searchNames ? .names : .contents
        let outcome = try await context.invoke(SearchFilesTool(), .init(root: root, query: step.query, mode: mode, limit: 300))
        let output = outcome.value
        guard !output.matches.isEmpty else {
            return ("No matches for \(step.query.debugDescription) under \(output.root) (\(output.scannedFiles) files scanned).", [], false, nil)
        }
        var text = "\(output.matches.count) match(es) under \(output.root), most relevant first:\n" + render(output.matches, query: step.query, linesPerFile: 2)
        if let reason = output.incompleteReason { text += "\n[incomplete: \(reason)]" }
        // Prefer a definition in source code over prose that happens to read like one ("`actor Dispatcher` owns …").
        let definitions = output.matches.filter { isDefinition($0, query: step.query) }
        func isCode(_ match: SearchFilesTool.Match) -> Bool { codeExtensions.contains((match.path as NSString).pathExtension.lowercased()) }
        func isTest(_ match: SearchFilesTool.Match) -> Bool { match.path.range(of: "test", options: .caseInsensitive) != nil }
        func isNamedAfter(_ match: SearchFilesTool.Match) -> Bool {
            ((match.path as NSString).lastPathComponent as NSString).deletingPathExtension == step.query
        }
        let preferred = definitions.first { isCode($0) && isNamedAfter($0) }
            ?? definitions.first { isCode($0) && !isTest($0) }
            ?? definitions.first(where: isCode)
            ?? definitions.first
        let definition = preferred.flatMap { match in
            match.line.map { Definition(path: (output.root as NSString).appendingPathComponent(match.path), line: $0) }
        }
        return (clip(text, limit), outcome.sources, true, definition)
    }

    static func parseDecision(_ value: JSONValue) -> Decision? {
        let thought = value["thought"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard value["action"]?.stringValue != "answer" else { return Decision(thought: thought, calls: [], isAnswer: true) }
        if value["action"]?.stringValue == "split" {
            let subtasks = (value["subtasks"]?.arrayValue ?? []).compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return Decision(thought: thought, calls: [], subtasks: Array(subtasks.prefix(maxSubtasks)))
        }
        let calls = (value["calls"]?.arrayValue ?? []).compactMap { call -> Step? in
            guard let raw = call["tool"]?.stringValue, let action = Action(rawValue: raw) else { return nil }
            let path = call["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let query = call["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let command = (call["command"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !$0.isEmpty }
            let destination = call["destination"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let content = call["content"]?.stringValue ?? ""
            switch action {
            case .runCommand where command.isEmpty: return nil
            case .moveItem where destination.isEmpty, .copyItem where destination.isEmpty: return nil
            case .createFile where path.isEmpty, .createFolder where path.isEmpty, .replaceText where query.isEmpty: return nil
            default: break
            }
            return Step(action: action, path: path.isEmpty ? "." : path, query: query, command: command, destination: destination, content: content)
        }
        return Decision(thought: thought, calls: calls)
    }

    /// Scratchpad for the next decision: each call with its observation, and the round's thought.
    static func scratchpad(_ observations: [Observation]) -> [(String, String)] {
        observations.map { observation in
            let label = observation.thought.map { "Thought: \($0)\nAction: \(observation.name)" } ?? observation.name
            return (label, observation.text)
        }
    }

    /// Keeps the scratchpad within budget by shortening the oldest observations first (spec §13 compaction).
    static func compact(_ observations: inout [Observation], budget: Int) {
        var total = observations.reduce(0) { $0 + $1.text.utf8.count }
        var index = 0
        while total > budget, index < observations.count - 1 {
            let before = observations[index].text.utf8.count
            observations[index].text = clip(observations[index].text, 300)
            total -= before - observations[index].text.utf8.count
            index += 1
        }
    }

    static func progressMessage(_ step: Step) -> String {
        switch step.action {
        case .listDirectory: "Listing \(step.path)"
        case .readFile: startLine(in: step.query).map { "Reading \(step.path) from line \($0)" } ?? "Reading \(step.path)"
        case .searchNames: "Searching for files named \(step.query.debugDescription) in \(step.path)"
        case .searchContents: "Searching for \(step.query.debugDescription) in \(step.path)"
        case .fileInfo: "Inspecting \(step.path)"
        case .gitStatus: "Checking Git status"
        case .gitDiff: "Reading \(step.query.lowercased() == "staged" ? "staged" : "unstaged") changes"
        case .gitLog: "Reading Git history"
        case .currentTime: "Checking the time"
        case .resolveDates: "Resolving dates"
        case .computerInfo: "Checking this Mac"
        case .localeInfo: "Checking language and region"
        case .runCommand: "Running `\(step.command.joined(separator: " "))`"
        case .createFile: "Creating \(step.path)"
        case .createFolder: "Creating folder \(step.path)"
        case .moveItem: "Moving \(step.path) to \(step.destination)"
        case .copyItem: "Copying \(step.path) to \(step.destination)"
        case .replaceText: "Editing \(step.path)"
        }
    }

    /// Runs one step through the dispatcher and renders a bounded, model-readable observation.
    static func perform(_ step: Step, context: TaskContext, limit: Int, workingDirectory: String) async throws -> (String, [SourceReference]) {
        guard step.action.takesPath else {
            return try await perform(step.action, path: workingDirectory, query: step.query, context: context, limit: limit)
        }
        if let result = try await performChange(step, context: context, workingDirectory: workingDirectory) {
            return result
        }
        let (path, note) = try resolve(step.path, workingDirectory: workingDirectory)
        if step.action == .runCommand {
            let (text, sources) = try await runCommand(step.command, in: path, context: context, limit: limit)
            return (note.map { "(\($0))\n" + text } ?? text, sources)
        }
        let (text, sources) = try await perform(step.action, path: path, query: step.query, context: context, limit: limit)
        return (note.map { "(\($0))\n" + text } ?? text, sources)
    }

    /// Resolves a model-proposed path. A path that does not exist is repaired by trying its trailing components
    /// inside the current folder ("~/.minie/Package.swift" → "./Package.swift"); if nothing matches, the step fails
    /// as "does not exist" without a permission prompt for a path the user never mentioned.
    static func resolve(_ proposed: String, workingDirectory: String) throws -> (path: String, note: String?) {
        let manager = FileManager.default
        let path = FileSystemPaths.canonical(proposed, relativeTo: workingDirectory)
        if manager.fileExists(atPath: path) { return (path, nil) }
        let components = (((proposed as NSString).expandingTildeInPath) as NSString).pathComponents.filter { $0 != "/" && $0 != "." }
        // The model often names the current folder itself ("./minie" or "minie/Sources" while inside minie).
        let folderName = (workingDirectory as NSString).lastPathComponent
        if let index = components.lastIndex(of: folderName) {
            let rest = components[(index + 1)...].joined(separator: "/")
            let candidate = rest.isEmpty ? FileSystemPaths.canonical(workingDirectory) : FileSystemPaths.canonical(rest, relativeTo: workingDirectory)
            if manager.fileExists(atPath: candidate) {
                return (candidate, "\(proposed) is the current folder; using \(candidate)")
            }
        }
        for start in components.indices {
            let tail = components[start...].joined(separator: "/")
            let candidate = FileSystemPaths.canonical(tail, relativeTo: workingDirectory)
            if manager.fileExists(atPath: candidate) {
                return (candidate, "\(proposed) does not exist; using \(candidate) instead")
            }
        }
        throw TaskFailure(.invalidInput, "\(proposed) does not exist.")
    }

    static func perform(_ action: Action, path: String, query: String, context: TaskContext, limit: Int) async throws -> (String, [SourceReference]) {
        let step = Step(action: action, path: path, query: query)
        switch step.action {
        case .listDirectory:
            let outcome = try await context.invoke(ListDirectoryTool(), .init(path: path, limit: 200))
            var text = "\(outcome.value.path) contains \(outcome.value.totalEntries) item(s):\n"
            text += outcome.value.entries.map { $0.kind == "directory" ? $0.name + "/" : $0.name }.joined(separator: "\n")
            return (clip(text, limit), outcome.sources)
        case .readFile:
            let outcome = try await context.invoke(ReadFileTool(), .init(path: path, startLine: startLine(in: query) ?? 1, maxBytes: limit))
            return (clip(renderRead(outcome.value), limit), outcome.sources)
        case .searchNames, .searchContents:
            guard !step.query.isEmpty else { throw TaskFailure(.invalidInput, "A search needs search text.") }
            let mode: SearchFilesTool.Mode = step.action == .searchNames ? .names : .contents
            let outcome = try await context.invoke(SearchFilesTool(), .init(root: path, query: step.query, mode: mode, limit: 40))
            let output = outcome.value
            var text = output.matches.isEmpty
                ? "No matches for \(step.query.debugDescription) under \(output.root) (\(output.scannedFiles) files scanned)."
                : "\(output.matches.count) match(es) under \(output.root):\n" + render(output.matches, query: step.query)
            if let reason = output.incompleteReason { text += "\n[incomplete: \(reason)]" }
            return (clip(text, limit), outcome.sources)
        case .fileInfo:
            let outcome = try await context.invoke(FileInfoTool(), .init(path: path))
            return (outcome.value.summary, outcome.sources)
        case .gitStatus:
            let outcome = try await context.invoke(GitTool(), .init(.status, directory: path))
            guard let status = outcome.value.status else { throw TaskFailure(.toolExecutionFailed, "Could not parse git status.") }
            return (clip(GitStatusHandler.render(status, repository: outcome.value.repository), limit), outcome.sources)
        case .gitDiff:
            let staged = query.lowercased().contains("staged") && !query.lowercased().contains("unstaged")
            let outcome = try await context.invoke(GitTool(), .init(staged ? .diffStaged : .diffUnstaged, directory: path))
            let text = outcome.value.text.isEmpty ? "No \(staged ? "staged" : "unstaged") changes." : outcome.value.text
            return (clip("\(staged ? "Staged" : "Unstaged") changes in \(outcome.value.repository):\n" + text, limit), outcome.sources)
        case .gitLog:
            let outcome = try await context.invoke(GitTool(), .init(.log, directory: path, limit: 15))
            return (clip("Recent commits (hash, author, date, subject):\n" + outcome.value.text, limit), outcome.sources)
        case .currentTime:
            let outcome = try await context.invoke(ClockTool(), .init())
            return (outcome.value.summary, outcome.sources)
        case .resolveDates:
            let outcome = try await context.invoke(DateResolverTool(), .init(text: query.isEmpty ? context.request.text : query))
            return (outcome.value.dates.isEmpty ? "No dates found in \(query.debugDescription)." : outcome.value.summary, outcome.sources)
        case .computerInfo:
            let outcome = try await context.invoke(ComputerInfoTool(), .init())
            return (outcome.value.summary, outcome.sources)
        case .localeInfo:
            let outcome = try await context.invoke(LocaleInfoTool(), .init())
            return (outcome.value.summary, outcome.sources)
        case .runCommand, .createFile, .createFolder, .moveItem, .copyItem, .replaceText:
            throw TaskFailure(.invalidInput, "\(action.rawValue) is handled separately.")
        }
    }

    /// File changes. Each goes through the mutation protocol of its tool: prepare, ask the user, recheck, apply,
    /// verify. Paths that do not exist yet are resolved against the current folder, never "repaired".
    static func performChange(_ step: Step, context: TaskContext, workingDirectory: String) async throws -> (String, [SourceReference])? {
        func newPath(_ path: String) throws -> String { try NewPath.canonical(path, relativeTo: workingDirectory) }
        switch step.action {
        case .createFile:
            let outcome = try await context.invoke(CreateFileTool(), .init(path: try newPath(step.path), content: step.content))
            return ("Created \(outcome.value.path) (\(outcome.value.bytes) bytes).", outcome.sources)
        case .createFolder:
            let outcome = try await context.invoke(CreateFolderTool(), .init(path: try newPath(step.path)))
            return (outcome.value.created ? "Created folder \(outcome.value.path)." : "\(outcome.value.path) already exists.", outcome.sources)
        case .moveItem, .copyItem:
            let (source, note) = try resolve(step.path, workingDirectory: workingDirectory)
            let mode: TransferItemTool.Mode = step.action == .moveItem ? .move : .copy
            let outcome = try await context.invoke(TransferItemTool(), .init(mode, source: source, destination: try newPath(step.destination)))
            let verb = mode == .move ? "Moved" : "Copied"
            return ((note.map { "(\($0))\n" } ?? "") + "\(verb) \(outcome.value.source) → \(outcome.value.destination).", outcome.sources)
        case .replaceText:
            let (path, note) = try resolve(step.path, workingDirectory: workingDirectory)
            // Snapshot first; the replacement applies only if the file is unchanged when the user approves.
            let snapshot = try await context.invoke(ReadFileTool(), .init(path: path, maxBytes: .max))
            let outcome = try await context.invoke(ReplaceTextTool(), .init(path: path, find: step.query, replacement: step.content, expectedDigest: snapshot.value.digest))
            return ((note.map { "(\($0))\n" } ?? "") + "Replaced \(outcome.value.replacements) occurrence(s) in \(outcome.value.path).", outcome.sources)
        default:
            return nil
        }
    }

    /// Runs a model-proposed program through `ExecTool`: argument array only (never a shell string), explicit
    /// approval of the exact command, blocked in offline/read-only mode, output captured rather than streamed.
    static func runCommand(_ command: [String], in directory: String, context: TaskContext, limit: Int) async throws -> (String, [SourceReference]) {
        guard let program = command.first else { throw TaskFailure(.invalidInput, "run_command needs a command.") }
        let arguments = ExecTool.Arguments(program: program, arguments: Array(command.dropFirst()), workingDirectory: directory, streamOutput: false)
        let outcome = try await context.invoke(ExecTool(), arguments)
        let output = outcome.value
        let status = output.exitStatus.map { "exit status \($0)" } ?? "terminated by signal \(output.terminatingSignal ?? 0)"
        var text = "$ \(command.map(ExecTool.quote).joined(separator: " "))   (in \(directory), \(status))\n"
        text += output.stdout.isEmpty ? "[no output]\n" : output.stdout
        if !output.stderr.isEmpty { text += "\n[stderr]\n" + output.stderr }
        if output.stdoutTruncated || output.stderrTruncated { text += "\n[output truncated]" }
        return (clip(text, limit), outcome.sources)
    }

    static let definitionPattern = #"\b(actor|class|struct|enum|protocol|extension|func|typealias|def|interface|type|fn)\s+"#

    /// Groups matches by file and puts files whose lines define the query (e.g. "actor Dispatcher") first,
    /// then source code, then other files, so a short list surfaces the most relevant places.
    static let codeExtensions: Set<String> = ["swift", "m", "mm", "c", "h", "cpp", "hpp", "rs", "go", "py", "js", "ts", "tsx", "kt", "java", "rb"]

    /// A code-looking declaration of `query`, not inside a comment or inline code in prose.
    static func isDefinition(_ match: SearchFilesTool.Match, query: String) -> Bool {
        guard let text = match.text,
              let regex = try? NSRegularExpression(pattern: definitionPattern + NSRegularExpression.escapedPattern(for: query) + #"\b"#),
              let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(found.range, in: text)
        else { return false }
        let before = text[..<range.lowerBound]
        let commentStarts = ["//", "/*", "*", "#", "--", ";"]
        if commentStarts.contains(where: { text.hasPrefix($0) }) || before.contains("//") { return false }
        // An odd number of backticks before the match means it is inside inline code in prose.
        return before.filter { $0 == "`" }.count % 2 == 0
    }

    static func render(_ matches: [SearchFilesTool.Match], query: String, linesPerFile: Int = 5) -> String {
        func isDefinition(_ match: SearchFilesTool.Match) -> Bool { Self.isDefinition(match, query: query) }
        var order: [String] = []
        var byFile: [String: [SearchFilesTool.Match]] = [:]
        for match in matches {
            if byFile[match.path] == nil { order.append(match.path) }
            byFile[match.path, default: []].append(match)
        }
        func rank(_ path: String) -> Int {
            if byFile[path]!.contains(where: isDefinition) { return 0 }
            return codeExtensions.contains((path as NSString).pathExtension.lowercased()) ? 1 : 2
        }
        let files = order.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        return files.map { path in
            let lines = byFile[path]!.sorted { isDefinition($0) && !isDefinition($1) }.prefix(linesPerFile)
            let details = lines.compactMap { match in match.line.map { "  \($0): \(match.text ?? "")" } }
            let marker = rank(path) == 0 ? " [defines \(query)]" : ""
            return ([path + marker] + details).joined(separator: "\n")
        }.joined(separator: "\n")
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        return String(decoding: Array(text.utf8.prefix(max(0, limit - 20))), as: UTF8.self) + "\n[truncated]"
    }

    static func dedupe(_ sources: [SourceReference]) -> [SourceReference] {
        var seen = Set<String>()
        return sources.filter { seen.insert("\($0.kind)|\($0.identity)|\($0.locator ?? "")").inserted }
    }
}

/// Extracts terms a request names explicitly: quoted text, identifiers (CamelCase, snake_case, dotted names),
/// file names, and capitalized words that are not at the start of a sentence.
enum SearchTerms {
    struct Term: Hashable {
        var text: String
        var isFileName: Bool
    }

    static let commonCapitalized: Set<String> = Set([
        "I", "Mac", "Minie", "Swift", "Apple", "What", "Which", "Where", "Who", "How", "Why", "When", "Find", "Show",
        "List", "Please", "The", "A", "An", "Is", "Are", "Does", "Do", "Can", "Could", "Tell", "Give", "Read",
    ]).union(Agent.knownFolders)

    static func extract(_ request: String) -> [Term] {
        var terms: [Term] = []
        func add(_ text: String) {
            let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: " .,;:!?()[]{}"))
            guard trimmed.count >= 3, !terms.contains(where: { $0.text == trimmed }) else { return }
            let isFileName = trimmed.range(of: #"^[\w-]+\.[A-Za-z0-9]{1,5}$"#, options: .regularExpression) != nil
            terms.append(Term(text: trimmed, isFileName: isFileName))
        }
        // Quoted text first: it is the most explicit.
        for pattern in [#""([^"]+)""#, #"`([^`]+)`"#, #"'([^']{3,})'"#] {
            let regex = try? NSRegularExpression(pattern: pattern)
            for match in regex?.matches(in: request, range: NSRange(request.startIndex..., in: request)) ?? [] {
                if let range = Range(match.range(at: 1), in: request) { add(String(request[range])) }
            }
        }
        let words = request.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var phrase: [String] = []
        func flushPhrase() {
            // Consecutive capitalized words form one term ("Private Cloud Compute").
            if phrase.count > 1 { add(phrase.joined(separator: " ")) } else if let single = phrase.first, single.count >= 3 { add(single) }
            phrase = []
        }
        for (index, raw) in words.enumerated() {
            let word = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?()[]{}\"'`"))
            let endsClause = raw.last.map { ",;:.!?)".contains($0) } ?? false
            let isFileName = word.range(of: #"^[\w-]+\.[A-Za-z0-9]{1,5}$"#, options: .regularExpression) != nil
            let isIdentifier = word.range(of: #"^[A-Za-z_][A-Za-z0-9_]*([a-z][A-Z]|_)[A-Za-z0-9_]*$"#, options: .regularExpression) != nil
            // Codes such as ADR-0001, RFC 9110-style tags, v2-beta.
            let isCode = word.range(of: #"^[A-Za-z]+-?[0-9]+[A-Za-z0-9-]*$"#, options: .regularExpression) != nil
            let sentenceStart = index == 0 || words[index - 1].hasSuffix(".") || words[index - 1].hasSuffix("?")
            let isCapitalized = word.first?.isUppercase == true && !sentenceStart && !commonCapitalized.contains(word)
            if isFileName || isIdentifier || isCode {
                flushPhrase()
                if word.count >= 3 { add(word) }
            } else if isCapitalized {
                phrase.append(word)
                if endsClause { flushPhrase() }
            } else {
                flushPhrase()
            }
        }
        flushPhrase()
        return terms
    }
}

extension Agent.Step {
    /// A thinker-chosen quick call; nil for unknown or mutating tools, which the quick path never runs.
    init?(quick call: ToolCall) {
        guard let action = Agent.Action(rawValue: call.tool), !action.isMutating else { return nil }
        self.init(action: action, path: call.path.isEmpty ? "." : call.path, query: call.query)
    }
}
