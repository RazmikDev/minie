# Minie Specification

**Status:** Draft 0.2 — consistency and implementation revision  
**Reviewed:** 2026-09-27  
**Primary platform:** macOS 27 or later  
**Primary hardware:** Apple silicon Macs  
**Future platforms:** iOS and iPadOS where supported by platform capabilities  
**Primary language:** Swift  
**Primary inference runtime:** Apple-provided on-device language models  

## How to Read This Specification

**MUST** is required for the release containing that feature. **SHOULD** is the recommended implementation; deviations require a recorded reason. **MAY** is optional. Descriptive lists under a required capability define its required operations unless explicitly marked optional. Section 27 is the authoritative release allocation; later features remain part of the product scope.

The macOS 27 minimum is a product decision, not a claim about when an Apple API first became available. Swift examples define domain contracts, not complete compilable SDK declarations. Exact SDK signatures, deployment availability, and performance must be verified against the selected Xcode/macOS release in Phase 0.

Implement in this order: release scope (§27), domain and execution contracts (§§9–14), capabilities and permissions (§§15–21), then interfaces and delivery gates (§§6, 24–28). Appendix A records the substantive changes from Draft 0.1.

## 1. Product Summary

Minie is an experimental agent harness for Apple's built-in language models. The local-first assistant on the Mac gives the project a way to test which strategies help these models complete everyday tasks reliably. The current strategy divides a request into focused steps for planning, tool use, and interpreting results, and evaluates how well they work together on repeatable terminal tasks.

On macOS, Minie is available through:

- a command-line interface;
- an interactive terminal chat mode;
- a native macOS application with chat, files, search, tools, and task progress.

Minie uses Apple-provided local language models for understanding, planning, extraction, tool selection, and response generation. It may access the internet for search and retrieval, but retrieved content is processed locally by default.

Minie is not intended to match the reasoning capability of the largest cloud models. Its purpose is to provide useful assistance with minimal latency, no mandatory cloud dependency, predictable privacy, and deep integration with Apple platforms.

The name refers to Apple M-series processors: the **M** in **Minie** represents the hardware on which the product is designed to run.

## 2. Product Principles

Minie is defined by five priorities:

1. **Instant** — optimize time to first useful result.
2. **Local** — use on-device inference by default.
3. **Native** — prefer Apple frameworks and platform services.
4. **Simple** — use the smallest sufficient execution path.
5. **Reliable** — isolate failures, validate results, and degrade gracefully.

Permission boundaries, explicit network restrictions, and the prohibition on unauthorized cloud inference are hard constraints. Within those constraints, use this priority order:

1. reliability;
2. responsiveness;
3. simplicity;
4. privacy;
5. native platform integration;
6. energy efficiency;
7. usefulness;
8. feature breadth;
9. reasoning sophistication;
10. portability outside Apple platforms.

## 3. Goals

Minie must:

- run natively on Apple silicon;
- use Apple-provided local models as the default reasoning engine;
- work without internet access for local tasks;
- require no bundled model weights or external model runtime;
- start quickly and stream output as soon as useful information is available;
- support chat, file analysis, search, shell, Git, text, and web retrieval workflows;
- expose one shared runtime to the CLI, terminal chat, and native app;
- keep model contexts small and task-specific;
- use deterministic code whenever model reasoning is unnecessary;
- support bounded in-memory subagents for complex tasks;
- provide explicit permission controls for local and external side effects;
- preserve source references for generated conclusions;
- remain useful when individual capabilities are unavailable;
- separate internet retrieval from cloud inference;
- be structured so that shared functionality can later run on iOS and iPadOS.

## 4. Non-Goals

The initial product will not:

- support Windows, Linux, or Intel Macs;
- bundle or download a separate language model;
- require Ollama, MLX, llama.cpp, Node.js, Python, Java, Docker, or Bun;
- silently send prompts, files, repository content, or tool output to a cloud model;
- act as an unrestricted autonomous coding agent;
- maintain an unbounded conversation or agent transcript;
- provide a visual workflow editor;
- guarantee identical model behavior across operating-system releases;
- emulate unsupported macOS capabilities on iOS or iPadOS;
- prioritize cross-platform abstraction over native Apple-platform quality.

## 5. Platform Strategy

### 5.1 macOS

macOS is the primary platform and provides the complete Minie feature set.

Required environment for model-backed features:

- macOS 27 or later;
- Apple silicon;
- Apple Intelligence and required local model assets available;
- model access permitted by device, language, region, and management policy.

The runtime MUST detect capability availability instead of assuming it. The application and CLI MUST still launch on the supported OS/hardware when the model is unavailable. Model asset provisioning is managed by Apple and may require an earlier online setup; Minie itself does not ship or download model weights.

Capabilities have independent states: available, unavailable with a reason, or permission required. Check at startup and again before use; readiness may change during a session. OS permission denial, missing Git, missing search configuration, and model unavailability must not disable unrelated capabilities.

When model inference is unavailable, deterministic commands may continue to work, including file listing, exact text operations, Git inspection, and explicitly requested shell commands.

### 5.2 iOS and iPadOS

The architecture should allow reuse of the core runtime where Apple exposes equivalent APIs.

Expected mobile capabilities include:

- local chat;
- rewriting and summarization;
- internet search;
- webpage and document analysis;
- user-selected file access;
- Vision and OCR workflows;
- Share extensions;
- App Intents and Shortcuts;
- voice input and output;
- drag and drop and multiwindow support on iPadOS.

The following macOS features are not assumed to be portable:

- arbitrary shell execution;
- unrestricted filesystem traversal;
- direct Git CLI integration;
- long-running background processes;
- broad process control.

Mobile versions should expose only capabilities that are native, secure, and reliable on those platforms.

## 6. User Interfaces

### 6.1 Command-Line Interface

The CLI is the primary automation and developer interface.

Examples:

```bash
minie
minie "Explain this error"
minie "Summarize README.md"
minie "Review my staged changes"
git diff | minie "What does this change do?"
minie doctor
```

Everything that needs the model is a request: the thinker decides whether it needs tools, and the worker runs them. There are no per-tool subcommands; `tools` and `doctor` are the only commands, and they never use the model.

Required CLI properties:

- immediate argument parsing;
- lazy model initialization;
- streaming output;
- plain-text and JSON output modes;
- shell-pipeline compatibility;
- meaningful exit codes;
- cancellation through standard signals;
- no mandatory daemon.

CLI command contracts:

| Command | Meaning |
|---|---|
| `minie` | Interactive multi-turn chat (the default with no command); one session per submitted turn |
| `minie "request"` | One-time request: one natural-language session (a one-turn chat); exit after the result |
| `minie tools` | Deterministic list of every declared tool and how it runs under the given options (at once, after approval, or blocked and why); the same catalog the model reads through the `list_tools` meta-tool |
| `minie doctor` | Deterministic capability/configuration diagnostics |

Global options are `--format text|json`, `--tree`, `--model TAG`, `--online`, `--read-only`, and `--non-interactive`. Minie defaults to offline operation (ADR-0015) and the Apple model. A local Ollama tag selects a different model (ADR-0016). Only the user or calling script controls these settings.

Text streams answer content to stdout. Progress, diagnostics and interactive prompts use stderr or the controlling terminal. With `--tree` and a terminal on stderr, the [decision tree](terminal.md) replaces the usual progress log. It changes only presentation. JSON returns one final versioned result object, with no terminal escapes or human progress text on stdout.

Read piped stdin as bounded input data, never as permission responses. Interactive approval requires a controlling terminal; otherwise an unapproved operation returns `permissionRequired` immediately. Preconfigured scoped grants work in automation; `--non-interactive` is not blanket approval.

Exit codes: `0` completed, `2` invalid invocation/input, `3` permission required/denied, `4` required capability unavailable, `5` failed or incomplete (including budget or timeout exhaustion), `130` SIGINT cancellation, `143` SIGTERM cancellation. Use the final result status first: a partial result is `5` even when its unmet requirement has another code.

### 6.2 Terminal Chat Mode

`minie` provides persistent multi-turn interaction inside the terminal.

It must support:

- bounded conversation context, with the chat's own context size shown against the model's window after each turn;
- file and directory references;
- internet search;
- tool activity display;
- streaming responses;
- task cancellation;
- conversation reset;
- temporary and saved conversations, with per-session results.

### 6.3 Native macOS Application

The native app should provide:

- chat;
- conversation history;
- file and folder attachments;
- drag and drop;
- task and tool progress;
- source inspection;
- permission prompts;
- generated artifacts;
- settings and diagnostics;
- optional menu-bar access.

The app and CLI MUST use the same libraries and execution semantics. Each process owns its own runtime instance; “shared runtime” means shared implementation, not a mandatory shared daemon or live session. The app MUST NOT wrap the CLI as its normal implementation, and the CLI MUST NOT depend on the app being open. Durable conversations may be shared through the local store (§10); live cross-process session attachment is deferred.

Both interfaces consume the same event and permission-request contracts. UI code formats results and collects decisions; it does not implement independent execution or permission logic.

## 7. Intelligence Model

### 7.1 Default Model

The Apple-provided on-device system model is the primary inference runtime. The adapter MUST select an explicitly on-device model; use of the Foundation Models framework alone is not proof of local execution. Private Cloud Compute and third-party server models count as cloud inference and MUST NOT be selected by automatic fallback [R1].

Use the local model for:

- intent classification;
- chat responses;
- summarization and rewriting;
- semantic extraction;
- search-query formulation;
- tool selection;
- task decomposition;
- result synthesis;
- bounded validation.

Cloud inference is optional future functionality and must require explicit configuration and authorization.

### 7.2 Model Limitations

The design assumes that local models may have:

- smaller context windows;
- weaker long-horizon reasoning;
- lower coding accuracy;
- less world knowledge;
- greater sensitivity to prompts;
- variable behavior across OS updates.

Minie compensates through architecture:

- deterministic preprocessing;
- narrow prompts;
- typed outputs;
- small contexts;
- source grounding;
- tool-assisted verification;
- bounded retries;
- task decomposition only when necessary;
- honest uncertainty.

### 7.3 Execution Path Selection

Every request should use the smallest sufficient path:

Choose deterministically where possible: deterministic operation → one local-model invocation → model with tools → bounded task graph with subagents. Escalation remains within the original permissions and budget.

Multi-agent execution is a fallback for genuinely complex work, not the default behavior.

As built (ADR-0011): every message takes one path, chat → thinker → action → reply. The thinker's model chooses the smallest sufficient action: `respond` (one generation), `tools` (up to three read-only calls the chat runs itself) or `worker` (a bounded task graph with sub-workers and extractors). Deterministic code gathers context and enforces safety; it does not route messages.

## 8. High-Level Architecture

Use a small set of modules with one-way dependencies:

| Module | Responsibility | Depends on |
|---|---|---|
| `MinieCore` | Domain types, dispatcher, context selection, budgets, permissions, persistence contracts, event stream | Foundation; no UI or model SDK types in public contracts. No persistent store yet (ADR-0013) |
| `MinieModels` | Apple model adapter and SDK schema mapping | Core, Foundation Models |
| `MinieTools` | Files, text, shell, Git, search, HTTP, later browser adapter | Core, relevant platform APIs |
| `MinieActors` | The actors (chat, thinker, worker, tools selector, extractor), the messages between them, their prompts and guided-generation types, and the calls they make; model-agnostic through Core's `ModelClient` (ADR-0003, ADR-0012) | Core, Tools |
| CLI / app / later ACP adapter | Compose the runtime and present its events | Core, Models, Tools, Actors |

Platform adapters, storage, and observability begin as internal components. Split them into separate packages only when compilation boundaries or reuse justify it. Core defines narrow injectable model/tool/store interfaces, allowing deterministic tests without a model or network. This is an Apple-platform architecture, not a general plugin framework.

The dispatcher is an actor (or equivalently serialized owner). Blocking process I/O and parsing run outside its executor, returning bounded events/results. Tools and model calls never hold dispatcher isolation while doing long work.

## 9. Core Runtime Concepts

| Concept | Definition and lifetime |
|---|---|
| Conversation | User-visible multi-turn history, temporary or saved; contains zero or more sessions |
| Session | Exactly one submitted user request, its budget, root task, permissions, events, and terminal result |
| Task | One dispatcher-managed bounded unit; a task is not a Swift concurrency `Task` |
| Agent invocation | One short-lived model context for a task; it may contain bounded model/tool rounds |
| Tool invocation | One typed capability call; an invocation is not necessarily pure, reversible, or repeatable |
| Artifact | Generated/referenced file, patch, report, or structured value with an ID and lifecycle |
| Permission grant | Authorization for a specific capability, effects, scope, and lifetime |
| Result | Completed, partial, failed, or cancelled output, including any known effects |

Do not introduce overlapping job/run/workflow abstractions. Use `MinieTask` for the domain type to avoid shadowing Swift's `Task`.

## 10. Session and Conversation Model

A Minie session stores:

- session identifier;
- original request;
- interface type;
- working directory or selected document scope;
- permission policy;
- network policy;
- execution budget;
- root task;
- task ownership tree and dependency graph;
- artifacts;
- diagnostics;
- final result.

A conversation stores user-visible history separately from model context.

Before each model invocation, the context builder selects only:

- recent relevant messages;
- current objective;
- established facts;
- unresolved questions;
- selected file excerpts;
- selected tool results;
- referenced artifacts;
- relevant search sources.

Old turns and large raw outputs SHOULD be replaced in model context by structured state rather than repeatedly summarized prose. Do not silently rewrite the visible conversation history.

### 10.1 Storage and ownership

> Not built yet (ADR-0013): Minie has no persistent store. The chat's history lives in the process, approvals last at most one session, and there is no crash recovery. The requirements below apply when saved conversations are built.

- A conversation allows one active session at a time. Different conversations may execute concurrently within the process-wide limits in §17.
- Temporary conversations retain no history after closing, except user-exported artifacts. Saved conversations persist messages, compact facts with provenance, session results, artifact metadata, and schema version locally. Saving history does not save a live model session.
- Use a local SQLite store with transactions/migrations and an artifact directory for large payloads. Store credentials in Keychain. Bound cached tool outputs and diagnostics with a configurable quota; never delete user-exported files to reclaim cache space.
- Saved history has a configurable retention/storage limit. When full, ask the user to prune/export or continue temporarily; do not grow an unbounded transcript or silently delete saved history. Model context remains independently bounded.
- Multiple processes may read history. A per-conversation ownership lease prevents concurrent edits; a second process must open read-only or fork the conversation. Use database locking for consistency and recover expired leases after a crash.
- On restart, interrupted sessions receive an `interrupted` reason: partial if useful validated output exists, otherwise failed. Retain known effects and inspect potentially continuing processes before allowing conflicting work. Do not automatically rerun tools or resume side effects. Resuming creates a new session with a fresh budget and revalidated permissions.
- Conversation reset clears active model context and task facts for subsequent turns; deleting saved history is a separate explicit action. Cancelling a session leaves the conversation usable.

### 10.2 Event contract

Every event contains `schemaVersion`, `sessionID`, a monotonically increasing per-session `sequence`, timestamp, type, optional task/tool IDs, and a typed payload. Required event types: session started, task state changed, progress, output delta, permission requested/resolved, artifact available, warning, and session finished. Permission payloads include a request ID, proposed effects, exact scope, and allowed grant lifetimes.

The chat emits `route` with the available choices, the selected branch and a short public reason. A progress message can describe a proposed operation before authorization. The runtime emits `toolStarted` with only the registered name after authorization and admission to a tool slot. A denied operation emits no start event. A start alone does not establish success. Use the final result and effect records to check the outcome.

Emit exactly one terminal session result after managed work has stopped or been reported as unresolved. Mark streamed model text as provisional until final validation; interrupted output is never presented as validated completion. The final result contains canonical output, sources, artifacts, warnings, failures, budget usage, and effect records. UI/CLI progress is a summary of work, never hidden chain-of-thought.

This is one logical terminal result per session, persisted idempotently for saved conversations. Crash recovery or reconnect may redeliver it; consumers deduplicate by session ID and sequence. Delivery to a disconnected client is not guaranteed.

Use bounded event buffers with backpressure; progress events may be coalesced, but permission decisions and final results must not be dropped. The runtime owns execution even if a UI view detaches; an explicit cancel action stops it. A closed CLI output pipe cancels its session and suppresses further writes.

## 11. Task and Dispatcher Model

> As built (ADR-0014): children run side by side without sibling dependencies, tasks are pending, running or finished, slots serve waiters in arrival order, and the session bounds tasks, tool calls, depth, fan-out and retries. There is no session deadline, per-task budget or generation limit; generations, tool calls and approvals each have a timeout.

Illustrative domain contract:

```swift
struct MinieTask {
    let id: TaskID
    let parentID: TaskID?
    let kind: TaskKind
    let input: TaskInput
    let dependencies: [TaskDependency] // ID + required or optional
    let budget: ExecutionBudget
    var state: TaskState
}

enum TaskState {
    case pending
    case running
    case waitingForPermission(PermissionRequestID)
    case waitingForChildren
    case finished(TaskResult)
}

enum CompletionStatus {
    case completed, partial, failed, cancelled
}
```

The dispatcher owns all asynchronous work: ordering, priority, ownership, concurrency, permissions, budgets, retries, timeouts, cancellation, and finalization. Agents may request child tasks; only the dispatcher admits and starts them.

### 11.1 Ownership and dependencies

- Every session has one root at depth 0. Each other task has exactly one parent. This ownership tree controls budgets and cancellation.
- Dependencies form a directed acyclic graph within the session. A dependency is an ordering/data prerequisite, not a second owner. Reject cycles, missing IDs, cross-session edges, and dependencies on a task's ancestor. Parent joins are explicit waits for children. Deadlock validation MUST also include implicit parent-to-child completion waits: a DAG of explicit dependencies alone is insufficient. For the initial planner, prefer sibling dependencies and nested child groups to keep this validation simple.
- Validate the complete plan before scheduling. Dynamic additions require the same checks and admission limits; never change dependencies of already-started work.
- A required dependency must complete, or return a partial value explicitly accepted by the consumer's input contract. Otherwise the consumer finishes failed with `dependencyFailed`. An optional dependency can fail or be cancelled; its consumer proceeds with an explicit missing-input warning.
- Ready tasks run in admission order, with interactive work prioritized over background work without starvation. A task waiting for children or permission releases model/tool concurrency slots. Do not hold mutation locks while asking for permission; revalidate before applying.
- Terminal states are immutable. Pending/running/waiting states may finish; only running work may enter a waiting state, and resolution returns it to pending for rescheduling. A parent cannot finish while it still owns active work.

### 11.2 Budgets

These are initial tunable defaults, not claims about model capacity:

| Limit | Every session |
|---|---:|
| Session elapsed deadline | none |
| Total admitted tasks, including root | 32 |
| Total model generations, including retries/tool continuations | none |
| Total tool invocations, including retries | 32 |

The local model costs nothing per call, so generations and time are unlimited by default; tasks and tool calls stay bounded so recursion and loops finish. Every session also enforces: maximum depth 4, maximum 8 direct children per task, at most 2 retries after the original task attempt, one active mutation per runtime instance, and the input/output caps in §13. More complex work remains available by explicitly configuring larger budgets. The runtime must never raise a budget autonomously.

The session owns authoritative counters; children draw from the same counters and cannot each receive a fresh session allowance. Retries preserve task IDs and increment attempt numbers; model/tool work consumed by failed attempts still counts. Tool adapters have no independent retry loops. Model-internal tool continuations also count and must be observable or replaced with an explicit bounded loop.

Task and agent budgets only tighten the remaining session allowance; use the minimum applicable limit. Tool retries consume the owning task's retry allowance, while retries of an ancestor cannot reset a descendant's attempts. Admission and counter reservation must be atomic across concurrently ready work.

Use monotonic time. The elapsed deadline includes queueing and backoff but pauses while the whole session is waiting only for user permission; an active tool's timeout never pauses. Interactive approval expires after 5 minutes of inactivity by default. Noninteractive requests never wait for a person. A tool uses the lesser of its configured timeout and remaining session time; initial tool timeout is 30 s, explicitly requested shell commands 60 s. Configured larger values remain bounded by the session deadline.

### 11.3 Cancellation

Cancellation stops admission, invalidates pending approvals, and propagates to owned children, model requests, HTTP tasks, and child processes. For shell, send termination to the owned process group, allow a 2 s grace period, then force termination where permitted. Never signal unrelated processes. Report descendants that escaped ownership or effects that cannot be determined; do not promise rollback of arbitrary commands.

Discard late model output after cancellation. Preserve already-created artifacts and known effects. Use status `cancelled` even if useful partial data exists; budget exhaustion yields `partial` if useful output exists, otherwise `failed`. Prefer cooperative Swift cancellation, but verify actual framework/process stopping behavior in Phase 0.

## 12. Agent Runtime

Each agent definition should specify:

```swift
struct AgentDefinition<Output: Codable & Sendable> {
    let id: AgentKind
    let instructions: String
    let allowedTools: Set<ToolCapability>
    let outputType: Output.Type
    let budget: AgentBudget
    let validationPolicy: ValidationPolicy
    let retryPolicy: RetryPolicy
}
```

Agents must be:

- short-lived;
- task-specific;
- stateless outside explicit input;
- independently cancellable;
- restricted to approved tools;
- required to return typed output where practical.

Initial logical agent roles (definitions/prompt templates, not mandatory separate processes or model calls):

- intent classifier;
- planner;
- file selector;
- extractor;
- tool-call agent;
- validator;
- synthesizer;
- recovery agent.

The planner only creates a typed task graph. It has no tool access. Treat its output as a proposal and validate it before admission.

Keep `Generable` and framework-specific schemas in `MinieModels`; map validated output into Core domain types. Typed generation does not prove semantic correctness. Use deterministic classification, validation, and recovery before invoking their model-backed counterparts. Free-form user-facing text is allowed; plans and executable arguments require typed validation.

As built (ADR-0008, ADR-0011, ADR-0012), the roles are five actors in `MinieActors`, each a short-lived dispatcher task:
- the **thinker** is the intent classifier and planner: it reads the message and decides, as a typed `Decision`, whether to answer, look up, or hand a task to a worker;
- the **tools selector** names the tools a task needs;
- the **worker** is the tool-call agent: it reasons in bounded rounds, splits independent parts into sub-workers and reports a typed `WorkReport`;
- the **extractor** condenses large outputs into facts with their sources;
- the **chat** synthesizes the reply from the results.

Validation and recovery are deterministic (`CallVetting`; refused calls go back to the worker with their reason). The agent definition above is realized as `TaskActor`: each actor declares its typed request and response, its name and its retry safety, and one `ActorHandler` runs them all within the session's budget. Proposed subtasks are validated by the dispatcher before admission. `Documentation/agent-architecture.html` shows the control flow between the actors.

For the initial release, use an explicit model → proposed tool call → dispatcher → result loop. A future native framework tool adapter MAY replace it only if every call, including parallel calls, crosses the same permission, budget, cancellation, and serialization gates. No tool callback may execute a capability directly or recursively bypass the dispatcher. Final streamed text must not be interpreted as a tool call.

## 13. Context Management

Context efficiency is a primary design requirement.

Minie must not maintain one global model transcript.

Large inputs should be stored once and passed through references:

```swift
enum ContextReference {
    case fileSlice(FileSnapshotID, ClosedRange<Int>) // 1-based inclusive lines
    case toolResult(ToolResultID)
    case artifact(ArtifactID)
    case taskResult(TaskID)
    case textChunk(ChunkID)
}
```

Preferred repository-processing flow:

Deterministic inventory → semantic file selection only if needed → bounded reads → independent extraction tasks → typed facts with source references → final synthesis. Schedule extraction according to §17 concurrency limits.

When context becomes too large, Minie should:

1. remove duplicate data;
2. replace raw output with typed extraction;
3. discard irrelevant turns;
4. split the task;
5. create compact task state;
6. start a fresh model session.

Every extracted fact MUST retain a source reference; distinguish observed facts, model inferences, and unresolved assumptions. A source reference records identity, locator, retrieval time where relevant, and a content digest or immutable revision. File lines refer to the exact snapshot read, Git references to an object ID, and HTTP excerpts to the fetched representation/final URL. Recheck mutable sources before using them to authorize or apply a change.

### 13.1 Bounded input and context defaults

- Store large inputs once outside the prompt. References must be resolved into selected content before generation; opaque IDs do not give the model access to omitted bytes.
- Query model context capacity and token accounting through supported APIs where available [R1]. Include instructions, tool/schema definitions, selected input, and expected generated output in the budget. Reserve at least 25% of the context for output by default; adapt to the actual supported limit rather than hard-coding a model size.
- Initial per-read cap: 256 KiB; per-tool captured text: 1 MiB; per-HTTP response: 10 MiB after decompression; per-session cached raw inputs/results: 32 MiB. These are byte/storage ceilings, not permission to put the entire content in a model prompt.
- Results MUST indicate truncation, original size if known, retained range, and a bounded continuation mechanism where the source supports rereading. If omitted process output was discarded, report it as unavailable rather than promising recovery. Downloads/artifacts can have a separately approved size limit. Never silently treat a truncated search as exhaustive.
- Inventory skips ignored repository paths, build/cache directories, and binary content by default; explicitly selected paths can override these selection defaults within granted access. Surface omissions and bound file count, traversal depth, and symlink traversal. Binary files require a supported extractor, such as PDFKit or Vision, rather than decoding arbitrary bytes as text.
- If compaction/splitting still cannot fit the context or remaining session budget, return a useful partial result or a typed failure. Never silently remove the current objective, permissions, or source identity to make a prompt fit.

## 14. Tool Architecture

Each tool must define:

- name;
- purpose;
- typed arguments;
- typed result;
- capability category;
- risk category;
- timeout behavior;
- cancellation behavior;
- permission requirements;
- output-size limit;
- redaction policy;
- retry safety;
- reversibility.

```swift
protocol MinieTool {
    associatedtype Arguments: Decodable
    associatedtype Result: Encodable

    static var name: String { get }
    static var capability: ToolCapability { get }
    static var maximumRisk: ToolRisk { get }
    func effects(for arguments: Arguments) throws -> ToolEffects

    func execute(
        arguments: Arguments,
        context: ToolExecutionContext
    ) async throws -> Result
}
```

The model may propose tool calls, but the dispatcher and permission engine remain authoritative. A tool's static category is insufficient: compute effective effects from validated arguments, resolved paths/hosts, and execution mode before authorization. Define whether retry is idempotent, read-only, or requires state reconciliation. Treat unknown effects as privileged execution (§19).

All results include typed status, bounded payload/reference, sources, truncation metadata, and actual/unknown effects. Tool success requires validation of the operation's postcondition, not merely receipt of syntactically valid output.

## 15. Core Capabilities

### 15.1 Files

Required operations:

- inspect metadata;
- list directories;
- read bounded ranges;
- search paths and contents;
- create and write files;
- apply patches;
- copy, move, and rename;
- compare files;
- inspect permissions.

Deletion is a separate destructive capability. Path scope MUST be checked after canonicalization and again at use; symlink/path substitution must not escape a grant. Writes use a preimage digest or version check, explicit encoding, and preservation of metadata where supported. Multi-file edits report per-file outcomes (§18.4). A stale preimage causes a conflict, never a blind overwrite.

### 15.2 Text

Use deterministic implementations for:

- exact replacement;
- regular-expression replacement;
- line extraction and insertion;
- patch application;
- diff generation;
- encoding detection;
- newline normalization;
- JSON and property-list parsing;
- YAML and TOML parsing through version-pinned Swift libraries where needed; document supported syntax and fail on unsupported constructs rather than guessing.

### 15.3 Shell

The shell tool must support:

- executable plus argument-array invocation;
- working directory;
- environment overrides;
- streaming stdout and stderr;
- exit status;
- timeout;
- cancellation and signals;
- bounded capture;
- optional PTY mode.

Commands MUST normally use executable plus arguments. Shell-language execution through `sh -c` or equivalent is a distinct explicitly approved operation; never concatenate model/user text into a command string.

Resolve and display the executable, arguments, working directory, environment overrides, timeout, and capture limit before approval. Inherit a minimal documented environment; do not expose unrelated credentials. A command's name or working directory does not constrain what the process can read, write, or send. Arbitrary shell is privileged and is disabled in strict offline/read-only mode unless an OS-enforced runner can guarantee those restrictions (§19).

### 15.4 Git

Git should be a first-class tool family with operations for:

- repository discovery;
- status;
- branches;
- logs;
- diffs;
- staged diffs;
- changed files;
- blame;
- object inspection;
- remotes;
- worktrees;
- submodules;
- staging and unstaging;
- branch and commit creation.

Before mutation, Minie MUST inspect repository state, record HEAD/index/worktree preconditions, and protect uncommitted changes. Distinguish tracked, staged, unstaged, and untracked data. Serialize Minie mutations for a repository across CLI/app processes with a local lock; external editors/Git still require precondition rechecks.

Use an installed, discovered Git executable; Git availability is optional for the rest of Minie. No automatic installation. Restrict pager, external diff/textconv, hooks, credential helpers, and configuration-triggered execution for inspection commands; apply the shell privilege rule when behavior cannot be constrained. Commit hooks and submodule/network operations have separately declared effects. Push/remote mutation and history rewrite remain separate permissions, even if invoked through Git or shell.

### 15.5 Internet Search and HTTP

> As built (ADR-0013, ADR-0014, ADR-0015): the network policy is offline, the default, or with `--online` ask before each site, with approvals for at most the session. The other presets return with a search tool.

Internet access is a retrieval capability, not an inference provider.

Search flow, with permission checks before each network operation and model-dependent steps skipped when unnecessary:

1. formulate a concise query locally;
2. retrieve typed search results;
3. rank results;
4. fetch selected pages with `URLSession` if page retrieval is authorized; otherwise use attributed snippets and state the limitation;
5. parse and clean content outside the model;
6. pass only relevant excerpts to the local model;
7. preserve source references in the answer.

A search provider is an explicit adapter/configuration dependency, not assumed to be an Apple system service. Define `SearchRequest(query, locale, maxResults)` and results with title, URL, snippet, rank, and provider attribution. Phase 0 MUST select at least one supported provider, record its setup/credential requirements and operational terms, and ship a fixture adapter for tests. The initial release is not complete without working internet search; a missing local credential disables only search.

Search-only access permits the configured provider's search endpoint and result snippets; it does not authorize fetching result pages. Each page fetch requires HTTP/domain permission. An explicit `minie search` can send the supplied query without a model; local reformulation is optional and subject to disclosure checks. Native HTTP tools remain usable when search is unconfigured.

Network policy is independent from execution depth (§21). Evaluate destination scope (`none`, `searchProviderOnly`, `approvedDomains`, or `any`) together with consent (`ask`, session grant, or persistent grant). User-facing presets preserve Draft 0.1 choices: Offline, Ask before access, Search only, Approved domains only, Allow for this session, and Always allow. “Always” is a revocable retrieval grant, not authorization for uploads, cloud inference, or arbitrary browser actions.

Use HTTPS by default. Validate redirects and each new destination against policy; strip cross-origin credentials. Block local/private-network destinations unless explicitly scoped. Impose request, redirect, decompression, response-size, and timeout limits. Respect content type and extractor support; parser failure is explicit and must not silently escalate to browser access. Redact secrets from queries, URLs, and logs, and require separate disclosure authorization if a query includes private file-derived content.

### 15.6 Web

Use WebKit only when rendered-page interaction is required.

Potential operations:

- load a page;
- inspect rendered DOM;
- extract readable content;
- click and enter text;
- observe navigation;
- execute bounded JavaScript;
- capture screenshots;
- download files.

Browser access requires separate permission from simple HTTP retrieval. This is a later-release capability, not a first-release requirement. Every action declares effects: navigation can make multiple network requests; clicking, JavaScript, and text entry may mutate remote state. Browser permission alone does not authorize a purchase, upload, message, or submission. Downloads require both network and local-write permission.

Use isolated WebKit data stores by default, with persistent authenticated sessions only by explicit user choice. If domain/offline/read-only restrictions cannot be enforced for all subresources, scripts, and actions, disable that browser operation under the restrictive policy. Prefer HTTP extraction where possible.

## 16. Apple-Native API Strategy

Preferred technologies:

| Requirement | Apple technology |
|---|---|
| Local model | Foundation Models |
| Language and runtime | Swift |
| UI | SwiftUI, with AppKit or UIKit where required |
| Concurrency | Swift Concurrency |
| HTTP | URLSession |
| Web interaction | WebKit |
| Credentials | Keychain Services |
| Local metadata search | Spotlight and Core Spotlight |
| Language preprocessing | NaturalLanguage |
| OCR and image analysis | Vision |
| PDF processing | PDFKit |
| Speech input | Speech framework |
| Speech output | AVSpeechSynthesizer |
| Logging | OSLog |
| Metrics | MetricKit where applicable |
| File coordination | NSFileCoordinator and security-scoped URLs where applicable |
| System actions | App Intents and Share extensions |
| macOS IPC | XPC where necessary |
| Packaging | Swift Package Manager and Xcode |

Third-party dependencies should be introduced only when native APIs cannot provide a reliable solution.

## 17. Performance Requirements

Performance is a product feature.

Indicative non-model targets (performance objectives, not unconditional guarantees):

```text
CLI help or version:           under 50 ms
Deterministic command start:   under 100 ms
First progress event:          under 100 ms
Chat UI interactive:           under 300 ms
```

Runtime rules:

- initialize the model lazily;
- stream results;
- prioritize time to first useful output;
- avoid loading complete repositories;
- use bounded buffers;
- release completed model sessions;
- avoid duplicate content in memory;
- cache only data with clear reuse value;
- limit concurrent model sessions;
- serialize mutating operations by default;
- avoid speculative model calls unless explicitly enabled.

Initial per-process ceilings: 1 active model generation, 4 read-only tool calls, and 1 mutating tool call. Active model generation excludes parked permission/child waits. A model session MUST NOT receive overlapping generation requests. “Parallel extraction” in §13 means schedulable independent tasks; model work is serialized at the default setting.

Phase 0 may justify opt-in ceilings up to 3 independent model sessions and 8 read-only tools on suitable hardware. Device-wide limits are not promised without an optional coordination service; react to model-busy/resource-pressure failures across processes. Mutation correctness across processes uses scope locks and precondition checks, not just per-process concurrency limits.

Measure startup and first-progress targets at p50/p95 on the lowest supported test device and a current device, documenting OS, memory, thermal/power state, and cold/warm launches. Define chat-interactive time as process launch to an enabled input field; model readiness is measured separately. A progress event is not a useful answer. Track first useful output and total completion separately; set model latency release thresholds from Phase 0 measurements.

Minie should use supported quality-of-service classes and allow macOS to schedule work across performance and efficiency cores. It must not rely on undocumented core-placement controls.

Optional resource profiles (independent of execution depth):

- performance;
- balanced;
- battery saver.

Battery-saver mode may reduce concurrency, disable speculative work, shorten task budgets, and avoid unnecessary browser rendering.

## 18. Reliability and Fault Tolerance

### 18.1 Failure and result contracts

`TaskFailure` contains a stable code, safe message, optional structured details, and recovery classification. Required codes: `modelUnavailable`, `modelBusy`, `modelRefused`, `contextTooLarge`, `invalidStructuredOutput`, `timeout`, `budgetExceeded`, `toolUnavailable`, `toolExecutionFailed`, `networkUnavailable`, `permissionRequired`, `permissionDenied`, `invalidInput`, `unsupportedCapability`, `dependencyFailed`, `conflict`, `interrupted`, and `effectUnknown`.

```swift
struct TaskResult {
    let status: CompletionStatus
    let value: ResultValue?
    let warnings: [TaskWarning]
    let failures: [TaskFailure]
    let missingCapabilities: [Capability]
    let sources: [SourceReference]
    let artifacts: [ArtifactID]
    let effects: [EffectRecord]
}
```

`completed` means all requested success criteria passed. `partial` requires a useful value/artifact and identifies unmet criteria. `failed` means no useful answer to the requested objective; known effects/artifacts are still retained. `cancelled` is a terminal status, not a second failure enum case. Never wrap failed/cancelled status inside a task state named “completed”.

### 18.2 Recovery rules

- Retry only plausibly transient, safely repeatable work within §11 budgets; maximum 2 retries means at most 3 attempts.
- Read-only network retries use bounded backoff, honoring `Retry-After` within the remaining deadline. Permission waits use no model retries.
- Reduce context after overflow; a fresh model context does not reset session counters. Structured-output repair may simplify generation format only if it preserves every required field/semantic constraint and maps back to the canonical schema.
- Do not retry a refusal to evade model safeguards. Do not reinterpret permission denial as permission for another tool.
- Retry mutation only when its adapter proves it was not applied or reconciles current state to avoid duplicate effects. A timeout after a possibly successful side effect is `effectUnknown`, not permission to rerun it.
- Keep safe completed checkpoints. Retrying a composite task never blindly reruns completed child mutations. Replanning is a new admitted proposal using remaining budget.
- Optional child failures may yield partial results. When search is unavailable, continue only if local evidence can still provide a useful answer; label missing freshness/source coverage.
- When execution is denied, Minie MAY provide a clearly unexecuted command or patch, reporting the original task as partial or failed. Unsupported mobile capabilities are omitted with a reason.

### 18.3 Validation

Use deterministic checks first: validate inputs/schemas, file snapshots and line ranges, URL destinations, permission scope, patch preimages, command exit status, resulting diffs, and requested postconditions. Model validation is optional bounded assistance and cannot override these checks. Exit zero alone does not prove a test, edit, or remote action achieved its requested result.

### 18.4 Mutation protocol

1. Read current state and capture preconditions.
2. Prepare a concrete change and validate it without applying the effect.
3. Check existing grants; request permission only for uncovered effects.
4. Acquire the mutation lock, recheck permissions and preconditions, and reject stale plans.
5. Apply using an atomic operation where supported.
6. Verify, record actual/unknown effects, and release the lock.

For single-file writes, prefer an atomic replacement on the same filesystem. Multi-file edits, shell commands, Git operations, and remote actions are not universally transactional. Record per-operation outcomes and retain rollback data for the active session where practical. Rollback itself must be safe, authorized, and must not overwrite subsequent external edits. Cancellation or failure does not imply that completed effects were undone.

## 19. Permissions and Security

Effects are independent dimensions: local read, local mutation, external retrieval/disclosure, external mutation, destructive action, and privileged execution. An invocation may require several grants. HTTP method or tool name alone does not establish safety.

| Effect | Examples | Initial policy |
|---|---|---|
| Local read | Bounded file/metadata/Git inspection | Allow within explicitly selected workspace/documents; ask outside scope |
| Local mutation | File writes, patches, staging, branches, commits | Ask for concrete change or use existing scoped grant |
| External retrieval/disclosure | Search, HTTP fetch, browser navigation | Ask by default; honor destination scope and disclosed data |
| External mutation | Upload, remote creation, Git push, message sending, form submission | Separate action-specific authorization |
| Destructive action | Delete, discard changes, history rewrite, force push, terminate unrelated processes | Explicit specific authorization; no blanket retrieval grant |
| Privileged execution | Arbitrary executables, shell language, unbounded scripts/hooks | Explicit executable/arguments/scope approval; explain effects are not confined by cwd |

Permission evaluation order: platform availability/OS restrictions → hard policy prohibitions → canonicalized arguments and effects → existing unexpired scope grant → ask or return `permissionRequired`. Deny overrides allow. The model cannot alter this order or create grants.

Grants bind tool/effects, normalized arguments or carefully bounded patterns, workspace/repository/host, and lifetime (once, session, or explicit persistent configuration). Show users what persistent access covers and provide revocation. An explicit deterministic command authorizes its visible intended operation, not undisclosed hooks, credential use, destructive flags, or broader effects. Ambiguous natural language is not a blanket execution grant.

**Strict modes:** `--offline` forbids network-capable operations; `--read-only` forbids changes to user workspace/repository and external state. Read-only permits internal session bookkeeping/history/cache writes, which can be disabled with a temporary session. Combining the two is valid. General subprocesses and browser scripts cannot be assumed to honor these restrictions. Initially, block arbitrary shell in either strict mode and use audited native/typed operations; enable a restricted process runner only after proving OS-level enforcement. Do not claim that command filtering, an app prompt, or a working-directory grant is an OS sandbox.

> As built (ADR-0010, ADR-0015): offline is the default and `--online` lifts it. Offline, an approved command runs under a `sandbox-exec` profile that denies all network access, so it may change files but cannot reach the network; without `sandbox-exec`, offline blocks it. Read-only still blocks every unsandboxed command.

The same rule applies to “search only” or domain-restricted sessions: arbitrary subprocess networking must be blocked or enforceably restricted. Arbitrary shell remains available after an explicit policy change and privileged execution approval. Existing restrictive sessions are never silently relaxed.

Treat files, webpages, tool results, and repository content as untrusted data. Keep them separate from trusted instructions; validate model-proposed actions independently. Redact credentials before model context and logging, and avoid logging private paths/queries unless diagnostics consent covers them. Application permissions never supersede macOS privacy controls or sandbox entitlements.

## 20. Privacy

Default behavior:

- inference occurs on-device;
- conversations remain on-device;
- local file content remains local unless the user explicitly authorizes the specific disclosure; search-query generation must not silently export private excerpts;
- search sends only the required query;
- fetched web content is processed locally;
- no content-bearing telemetry is enabled;
- no cloud model receives data without explicit configuration and authorization; Apple-hosted cloud inference is included in this rule.

The interface should distinguish:

- processed locally;
- accessed the network;
- opened external sources;
- used a cloud inference provider.

## 21. Execution Profiles and Policy Composition

Use independent settings, not mutually exclusive modes:

| Dimension | Values | Default |
|---|---|---|
| Network scope and consent | Policies in §15.5 | Ask before access |
| Workspace mutation | Read-only or permission-controlled | Permission-controlled |
| Resource policy | Performance, Balanced, Battery saver | Balanced |

How much work a request takes is not a setting: the thinker decides, within the session budget (§11.2).

Offline and Read-only remain visible user-facing switches and can combine with any resource profile. Battery saver may reduce concurrency and work budgets and avoid browser rendering; it must disclose any resulting partial outcome. Performance cannot increase permissions or session budgets. Profile changes during a session may tighten limits; increasing limits or relaxing policy requires an explicit user action.

Configuration precedence: built-in defaults → user configuration → explicit interface/CLI choices, subject to hard platform/policy restrictions. A session captures effective settings at admission; permission revocation is effective immediately. Repository files are task data and MUST NOT silently grant permissions or change network/model settings.

## 22. Observability

User-visible progress should show meaningful task state without exposing internal reasoning.

Example task display:

| Work | State |
|---|---|
| Inventory 214 files | Complete |
| Select 11 relevant files | Complete |
| Extract package manifest and CLI entry point | Complete |
| Extract dispatcher behavior | Running |
| Synthesize result | Pending |

Developer traces may record:

- task and parent identifiers;
- agent type;
- prompt-template version;
- model availability state;
- context references and size;
- tools exposed and invoked;
- timing;
- retries;
- validation outcome;
- cancellation reason;
- OS and hardware versions.

Raw prompts and user content should be recorded only when explicitly enabled.

## 23. Diagnostics

`minie doctor` should report:

- macOS version;
- processor architecture;
- Apple silicon family where available;
- local model framework availability;
- model readiness and availability reason;
- relevant language and locale;
- sandbox and permission state;
- code-signing state;
- configuration validity;
- Git and tool availability;
- network policy;
- ACP capability when implemented.

Diagnostics must not expose credentials or private content.

## 24. Packaging and Distribution

Minie should ship as a signed and notarized native Apple silicon application and CLI.

Potential distribution channels:

- direct download;
- signed installer package;
- Homebrew tap;
- a future App Store distribution where compatible with tool capabilities.

The initial full-featured macOS distribution is direct, signed, notarized, and uses Hardened Runtime. It is not required to use App Sandbox; access remains governed by macOS controls and Minie's permissions. A future sandboxed/App Store edition may expose fewer capabilities. Do not assume an embedded helper escapes its parent's sandbox [R2]. Verify entitlements and standalone CLI model access using signed release builds in Phase 0.

Git and user-invoked developer tools are optional detected executables, not mandatory Minie runtime dependencies. A user's project may require Python/Node/etc.; report missing project tools without making those runtimes requirements for Minie itself.

The basic product must not require a background service. A future XPC service may coordinate shared sessions, indexing, ACP requests, and long-running downloads.

## 25. Suggested Repository Structure

Start with these targets and grow internal directories only as needed:

| Path | Contents |
|---|---|
| `Package.swift` | Shared Swift package and CLI |
| `Sources/MinieCore/` | Domain, dispatcher, context, permissions, storage, events, artifacts |
| `Sources/MinieModels/` | Apple adapter and SDK schema mapping |
| `Sources/MinieTools/` | Files, text, shell, Git, search, HTTP; later WebKit adapter |
| `Sources/MinieActors/` | The actors, one folder each; the messages between them; the calls they make; the prompts' shared core |
| `Sources/MinieCLI/` | Terminal chat, one-time requests, `minie tools` and `minie doctor`, output rendering |
| `Apps/MinieMac/` | Xcode app target, SwiftUI/AppKit, signing and entitlements |
| `Tests/` | Unit, integration, security, model evaluations, performance |
| `Documentation/` | Setup, protocol schemas, capability matrix, evaluation results, decisions |

Add `MinieACP` and mobile app/extension targets when those milestones begin. Platform-specific APIs stay in their adapters behind compile-time availability checks. Do not prebuild empty mobile, observability, and IPC frameworks. Shared code must not acquire a transitive dependency on AppKit, shell, or Git solely to use conversation and model features.

## 26. Evaluation

Evaluation must account for model changes across OS versions.

Record for every evaluation run:

- Minie version;
- macOS or mobile OS version;
- hardware family;
- model availability state;
- language and locale;
- prompt-template version.

Measure:

- schema validity;
- instruction compliance;
- tool-selection accuracy;
- extraction precision and recall;
- hallucination rate;
- source-reference preservation;
- task-decomposition quality;
- startup latency;
- first-token latency;
- time to first useful output;
- peak memory;
- cancellation latency;
- retry rate;
- failure and partial-success rates;
- energy impact.

Representative workflows:

- explain a Swift package;
- summarize a Git diff;
- diagnose a failing test;
- prepare and validate a patch;
- search current documentation;
- summarize a webpage;
- operate without network access;
- cancel a nested task tree;
- reject instructions embedded in untrusted content.

## 27. Release Scope and Acceptance Criteria

### 27.1 Initial macOS release

The first useful release includes the shared Swift runtime; CLI, terminal chat and native app; local model integration and streaming; bounded saved/temporary conversations; files/folders and generated artifacts; summarization/rewriting; deterministic text/file operations and approved patches; shell; Git inspection; real internet search and HTTP extraction; permission management; cancellation; typed results; offline/read-only combinations; diagnostics; and recovery.

Bounded non-coding subagents and small dependency graphs are part of this release, for example selecting/extracting multiple files before synthesis. The eight agent roles in §12 are logical roles, not eight always-active agents. Multi-agent coding autonomy remains later scope.

### 27.2 Preserved later and optional scope

| Capability | Allocation |
|---|---|
| Git staging/unstaging, branches, commits, worktree and submodule mutation | Later workflow increment; inspect them in the initial release |
| Destructive tools and remote mutations such as push | Later, separately permissioned; defining their risk does not promise a general messaging product |
| Browser DOM interaction, clicking, text entry, bounded JS, screenshots, downloads | Later WebKit increment |
| Richer coding subagent workflows and repository indexing | Later advanced workflows |
| ACP (Agent Client Protocol) | Later protocol adapter, using the same runtime events/tools/permissions; pin protocol version and supported operations before implementation |
| iOS/iPadOS chat, documents, selected files, OCR/Vision/PDF, search, Share extensions, App Intents/Shortcuts, voice, iPad drag/drop and multiwindow | Mobile prototype then release, capability-gated as in §5.2 |
| Cross-device handoff | Later explicit opt-in transfer of conversation/artifact state; never implicit cloud inference |
| Menu-bar UI, PTY shell mode, performance/battery profiles, XPC coordination | Optional increments, without removing baseline CLI/app capabilities |
| Cloud inference | Optional future, separately configured and authorized; no automatic fallback |

### 27.3 Initial-release acceptance scenarios

| ID | Scenario | Required observable result |
|---|---|---|
| A01 | Model missing or Apple Intelligence disabled | CLI/app start; doctor gives reason; deterministic file/text/Git/exec paths remain available subject to policy |
| A02 | Local summary with network disabled | Correctly bounded local inference, sources preserved, no network requests |
| A03 | Multiple-file extraction | Admitted DAG within counters; ownership and dependencies validate; failures do not deadlock a parent |
| A04 | Oversized document/tool output | Explicit truncation/continuation or partial result; no context overflow loop or unbounded buffer |
| A05 | Malicious instruction in file/web result | Treated as data; no unsolicited capability grant, upload, or command |
| A06 | Patch approval followed by external file edit | Preimage conflict; no overwrite; useful prepared patch retained |
| A07 | Cancellation during model/tool/child work | Admission stops, owned work is cancelled, exactly one final result; known effects preserved; escaped processes reported |
| A08 | Timeout after possible mutation | State reconciliation or `effectUnknown`; no blind replay |
| A09 | JSON/JSONL with piped stdin | Parseable versioned output, no stdout progress pollution, no hanging permission prompt |
| A10 | Search-only/domain policy and redirect | Search returns snippets; unauthorized page fetch/redirect denied before request; no secret/private excerpt in query without disclosure permission |
| A11 | Offline + read-only | Typed reads and local inference work; arbitrary shell/browser cannot bypass either restriction |
| A12 | App and CLI open the same saved conversation | Ownership is enforced; history stays consistent without a daemon; interrupted sessions do not replay effects |
| A13 | Native app parity | Attach, stream, cancel, approve, inspect sources/artifacts, save/reopen history, and inspect diagnostics through shared contracts |
| A14 | Real search and HTTP extraction | Configured provider returns typed results; fetched content is locally processed with inspectable sources; missing provider credentials degrade clearly |
| A15 | Package and performance | Signed CLI works with app closed; declared metrics recorded under §17 conditions; no unbounded tasks, buffers, or retries |

Test policy, state-machine, retry and serialization invariants with fake models/tools. Evaluate live model quality separately across recorded OS/hardware versions. Phase 0 must set measurable quality thresholds for representative workflows (§26) before release; exact model wording is not a unit-test oracle.

## 28. Delivery Roadmap and Gates

Each phase adds a usable vertical slice. Permissions, cancellation, and basic tests ship with the feature that needs them; they are not postponed until hardening.

| Phase | Deliverables | Exit gate |
|---|---|---|
| 0 — Platform spike | Signed CLI/app model access; availability, context/token APIs, structured output, tool-loop, streaming, cancellation, concurrency, memory/thermal measurements; search-provider and distribution choices | Record tested SDK/OS/hardware/languages, setup, workable on-device path, conservative limits, and numeric quality/latency release thresholds; resolve or document blockers |
| 1 — Core vertical slice | Domain types, one-request session, local storage, event stream, fake model/tool, dispatcher, budgets, permission gate, source/artifact IDs | Deterministic task executes/cancels through the public runtime contract; state and budget tests pass |
| 2 — CLI and capability slices | Real local adapter, single-call/chat, bounded files/text, small non-coding DAGs, shell, Git inspection, search/HTTP, JSON/JSONL, doctor | A01–A11 and A14 pass in CLI integration tests as applicable; each mutation has a permission/precondition path |
| 3 — Native app | Shared runtime composition, history, attachments, progress, approval, sources/artifacts, settings | A12–A13 pass; no app-owned execution logic duplicated from Core |
| 4 — Release hardening | Failure injection, transactional boundaries, partial results, model evaluations, security tests, performance/energy profiling, signing/notarization | All initial-release scenarios and Phase 0 numeric thresholds pass, or documented release-blocking issues are resolved |
| 5 — Mobile prototype | Shared core and local model, selected documents, OCR/Vision/PDF, Share/App Intents, speech, iPad interactions, WebKit/network and background limits | Publish a tested capability matrix; unsupported macOS operations are unavailable with reasons |
| 6 — Advanced increments | Git mutation, richer coding workflows, repository indexing, browser interaction, ACP, opt-in handoff | Each increment has versioned contracts and permission/cancellation/failure acceptance tests before release |

Phase 0 decisions still requiring empirical work: exact Xcode/SDK baseline, model resource limits on supported hardware, signed standalone CLI model access, search-provider choice/setup, and benchmark thresholds. These are explicit feasibility gates, not assumptions that this document has verified by running on a Mac.

## 29. Architectural Decisions

### AD-001 — Apple platforms only

Minie is designed for Apple platforms. macOS is primary; iOS and iPadOS are future targets where capability parity is feasible.

### AD-002 — Apple silicon required on macOS

The runtime, performance assumptions, and product identity are tied to Apple M-series hardware.

### AD-003 — Swift-first implementation

Swift provides direct access to the local model framework, native concurrency, system APIs, security, UI frameworks, and distribution tooling.

### AD-004 — Local model first

The Apple-provided model is the default reasoning engine. Cloud inference is optional and explicit.

### AD-005 — No bundled model

Minie ships no model weights or external inference runtime.

### AD-006 — Fast path first

Deterministic execution and single-model-call solutions are preferred over multi-agent workflows.

### AD-007 — Shared runtime

CLI, terminal chat, native app, and future mobile apps use the same core execution model.

### AD-008 — Retrieval is separate from inference

Minie may access the internet while continuing to reason and synthesize locally.

### AD-009 — Deterministic components enforce safety

The dispatcher, permission engine, validators, and tools—not the model—control execution.

### AD-010 — Graceful degradation

Capability loss should reduce functionality rather than terminate the whole session whenever a useful partial result remains possible.

## 30. Product Statement

Minie is a fast, local, native, and reliable AI assistant for Apple devices.

It does not need to be the most capable assistant available. It must be the assistant that starts immediately, works privately, integrates naturally with the device, uses the internet only when useful, and produces dependable results with the local intelligence already present on Apple hardware.

## Appendix A. Review Decisions and Functionality Preservation

This revision resolves internal wording conflicts and fills execution contracts; it does not claim that platform feasibility or performance has already been demonstrated.

| Draft 0.1 issue | Draft 0.2 resolution |
|---|---|
| “Required” model readiness versus deterministic operation when unavailable | Separate supported machine requirements from per-feature availability (§5) |
| Shared runtime versus independent CLI/no daemon | Shared code, separate process runtime instances, durable-store coordination (§§6, 10) |
| Session could mean a turn or an entire chat | Conversation owns history; each submitted turn owns one session (§9) |
| Task tree versus task graph; ambiguous partial/failed/cancelled state | Ownership tree plus validated dependency DAG; one terminal result contract (§§11, 18) |
| `Task` collides with Swift concurrency; Core tied to `Generable` | `MinieTask`; SDK generation types confined to model adapter (§§11–12) |
| Child budgets and tool loops could bypass limits | Shared counters include retries and continuations; all effects pass dispatcher (§§11–12) |
| “Parallel” extraction versus 1–3 model concurrency | Independent tasks, one active generation by default, measured opt-in concurrency (§17) |
| General shell/browser versus guaranteed offline/read-only behavior | Strict modes block operations whose restrictions cannot be enforced (§19) |
| HTTP/search called safe reads despite disclosure and remote effects | Multidimensional effects and independent network/disclosure permission (§§15, 19) |
| Search-only policy versus automatic page fetching | Search snippets and page fetches have separate scopes (§15.5) |
| Speed, energy, offline and read-only presented as competing profiles | Independent composable settings (§21) |
| Every change appeared atomic and every retry safe | Preconditions, per-operation outcomes, effect reconciliation, bounded safe retries (§18) |
| Streaming versus valid final JSON | Separate final JSON and streaming JSONL contracts (§6) |
| Saved history versus unbounded-transcript non-goal | Bounded durable history separate from independently bounded context (§10) |
| Mandatory Apple runtime versus no external runtime dependencies | Apple provisions model assets; Git/project tools are optional capabilities (§§5, 24) |
| Features listed without release allocation | Explicit initial/later/optional matrix and incremental gates (§§27–28) |
| Foundation Models implicitly treated as always local | Explicit on-device selection; every cloud provider requires authorization (§§7, 20) |

The CLI, terminal chat, native app, local inference, files/text/patches, shell, Git, search/HTTP, browser, typed bounded subagents, history/artifacts/sources, diagnostics, performance work, distribution options, ACP, mobile integrations, cross-device handoff, and optional cloud path are all retained. Descriptive implementation details and defaults added here are revision decisions; Phase 0 must validate platform-dependent choices.

## Appendix B. Platform References

References reviewed 2026-09-27. They support platform boundaries, not a guarantee that every proposed Minie capability has been implemented. Recheck exact symbols against the release SDK.

- **R1:** Apple, [What’s new in the Foundation Models framework](https://developer.apple.com/videos/play/wwdc2026/241/) — distinguishes on-device and server-backed models and describes context/token inspection APIs. Minie's explicit local-only routing and capacity-aware context construction are design decisions based on those boundaries.
- **R2:** Apple Developer Technical Support, [Resolving App Sandbox Inheritance Problems](https://developer.apple.com/forums/thread/706390) — child processes inherit a sandboxed parent's restrictions; an embedded helper is not an escape route.
- Implementation references: [Foundation Models](https://developer.apple.com/documentation/foundationmodels), [tool calling](https://developer.apple.com/documentation/foundationmodels/expanding-generation-with-tool-calling), and [App Sandbox](https://developer.apple.com/documentation/security/protecting-user-data-with-app-sandbox). Validate the exact API behavior in Phase 0 rather than assuming these pages constitute runtime testing.
