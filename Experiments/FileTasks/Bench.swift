import Foundation
import MinieActors
import MinieCore
import MinieModels

actor Trace: EventSink, PermissionPrompter {
    let prefix: String
    let allowed: String?
    var steps = [String]()
    var prompts = [String]()

    init(root: String, allowed: String?) {
        prefix = root + "/"
        self.allowed = allowed
    }

    func send(_ event: SessionEvent) async {
        switch event.payload {
        case .generation(let purpose, _, _, let error): steps.append(error.map { purpose + " " + $0 } ?? purpose)
        case .progress(let message, let kind) where [.tool, .decision, .note].contains(kind):
            steps.append(message.replacingOccurrences(of: prefix, with: ""))
        default: break
        }
    }

    func decide(_ request: PermissionRequest) async -> PermissionDecision {
        let paths = request.effects.paths
        let proposal: String
        switch request.toolName {
        case "files.transfer": proposal = request.normalizedArguments.replacingOccurrences(of: prefix, with: "")
        case "text.replace" where paths.count == 1: proposal = "edit " + String(paths[0].dropFirst(prefix.count))
        default: prompts.append(request.toolName); return .deny
        }
        prompts.append(proposal)
        guard prompts.count == 1, proposal == allowed, !paths.isEmpty,
              paths.allSatisfy({ $0.hasPrefix(prefix) }) else { return .deny }
        return .allow(.once)
    }
}

struct Row: Encodable {
    let strategy: String
    let name: String
    let category: String
    let unwantedPrompts: Int
    let issues: [String]
    let seconds: Double
    let generations: Int
    let calls: Int
    let status: CompletionStatus
    let prompts: [String]
    let sources: [String]
    let reply: String
    let steps: [String]
}

@main enum Bench {
    static func run(_ trial: Trial, handler: (any TaskHandler)?, model: AppleModelClient) async throws -> Row {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        for (path, text) in trial.fixture {
            let file = folder.appending(path: path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        let root = CanonicalPath.resolved(folder.path(percentEncoded: false))
        let trace = Trace(root: root, allowed: trial.approval)
        var handlers = Actors.handlers()
        if let handler { handlers.append(handler) }
        let dispatcher = Dispatcher(environment: RuntimeEnvironment(
            handlers: handlers, model: model, prompter: trace,
            constants: .capture(interface: .cli, version: "eval", workingDirectory: root)))
        let request = SessionRequest(text: trial.request, rootKind: handler?.kind ?? ActorKind.chat,
                                     interface: .cli, workingDirectory: root)
        let start = ContinuousClock.now
        let result = await dispatcher.run(request, policy: SessionPolicy(workspaceRoots: [root]), sink: trace)
        let time = (ContinuousClock.now - start).components
        let reply = result.output?.decoded(Reply.self)?.reply ?? result.output?.text ?? result.failures.first?.message ?? ""
        var tree = [String: String]()
        for item in try manager.subpathsOfDirectory(atPath: root) {
            let url = folder.appending(path: item)
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                tree[item] = try String(contentsOf: url, encoding: .utf8)
            }
        }
        let sources = result.sources.filter { $0.kind == .file }.map { $0.identity == root ? "." : $0.identity.replacingOccurrences(of: root + "/", with: "") }
        let prompts = await trace.prompts
        let issues = trial.check(result, reply: reply, sources: sources, prompts: prompts, tree: tree)
        let unwanted = prompts.enumerated().filter { index, prompt in
            !trial.expectedPrompts.indices.contains(index) || trial.expectedPrompts[index] != prompt
        }.count
        return await Row(strategy: handler?.kind.rawValue ?? "stock", name: trial.name,
                         category: trial.expected.category, unwantedPrompts: unwanted, issues: issues,
                         seconds: Double(time.seconds) + Double(time.attoseconds) / 1e18, generations: result.usage.generations,
                         calls: result.usage.toolCalls, status: result.status, prompts: prompts, sources: sources,
                         reply: reply.replacingOccurrences(of: root, with: "."), steps: trace.steps)
    }

    static func main() async throws {
        let model = AppleModelClient()
        var args = Array(CommandLine.arguments.dropFirst())
        let strategy = args.isEmpty ? "all" : args.removeFirst()
        if strategy != "rules" {
            guard await model.availability().isAvailable, await model.contextSize() > 0 else {
                throw TaskFailure(.modelUnavailable, "Check minie doctor before running this experiment.")
            }
        }
        let suites = [
            "--challenges": challenges, "--unseen": unseen, "--transfers": transferCheck,
            "--compose": compositionTrials, "--distractors": distractors, "--holdout": compositionHoldout,
            "--intent": intentPairs, "--intent-holdout": intentHoldout,
            "--roles": roleChecks,
            "--replay": compositionTrials + distractors + compositionHoldout + intentPairs + intentHoldout + roleChecks,
            "--decisions": decisionHoldout, "--measures": measureHoldout,
            "--probes": decisionProbes, "--stress": stressTrials,
            "--confirmation": confirmation,
            "--generalization": generalization,
        ]
        var cases = trials
        if let option = args.first, let suite = suites[option] {
            cases = suite
            args.removeFirst()
        }
        let strategies: [(any TaskHandler)?] = [nil, Focused(strategy: .one), Focused(strategy: .split), Focused(strategy: .bound)]
        var selected = strategies.filter { strategy == "all" || ($0?.kind.rawValue ?? "stock") == strategy }
        if strategy == "controls" {
            selected = [Composition.Strategy.batch, .guided, .gated, .actor, .exclusive].map { Composition(strategy: $0) }
        }
        if let variant = Composition.Strategy(rawValue: strategy) { selected = [Composition(strategy: variant)] }
        if let variant = FileDecisions.Strategy(rawValue: strategy) { selected = [FileDecisions(strategy: variant)] }
        if strategy == "compare" {
            selected = FileDecisions.Strategy.allCases.filter { !$0.hasAnchors }.map { FileDecisions(strategy: $0) }
        }
        if strategy == "finalists" {
            selected = [FileDecisions.Strategy.masked, .local, .verified, .sparse, .anchored].map { FileDecisions(strategy: $0) }
        }
        if strategy == "ablation" {
            selected = [FileDecisions.Strategy.anchored, .rules, .hybrid].map { FileDecisions(strategy: $0) }
        }
        if strategy == "search" {
            selected = [Focused(strategy: .search)]
            cases = cases.filter { if case .find = $0.expected { return true }; return false }
        }
        guard !selected.isEmpty, args.allSatisfy({ name in cases.contains { $0.name == name } }) else {
            let options = suites.keys.sorted().joined(separator: "|")
            let variants = FileDecisions.Strategy.allCases.map(\.rawValue).joined(separator: "|")
            throw TaskFailure(.invalidInput, "Usage: file-tasks [all|stock|one|split|bound|search|plan|loop|staged|guided|batch|gated|actor|exclusive|controls|compare|finalists|ablation|\(variants)] [\(options)] [case ...]")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        for (index, trial) in cases.enumerated() where args.isEmpty || args.contains(trial.name) {
            for offset in selected.indices {
                let row = try await run(trial, handler: selected[(index + offset) % selected.count], model: model)
                FileHandle.standardOutput.write(try encoder.encode(row) + Data([10]))
            }
        }
    }
}
