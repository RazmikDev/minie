# Minie Implementation Plan

**Based on:** `minie-spec.md` Draft 0.2 (2026-09-27)
**Starting point:** empty repository (spec only)
**Local toolchain observed:** macOS 27.0 (26A428), Swift 6.4, Command Line Tools only (SDK 27.0 includes `FoundationModels`, `PDFKit`, `WebKit`). Full Xcode is required from Phase 0 step 0.6 (signed builds) and Phase 3 (app target).

This plan follows the spec's own order (§27 scope → §§9–14 contracts → §§15–21 capabilities → §§6, 24–28 interfaces and gates) and its phase gates (§28). Each phase ends in a runnable vertical slice; permissions, cancellation, and tests ship with the feature that needs them.

## Status (2026-09-27)

| Phase | State |
|---|---|
| 0 | Partially done — see `phase0-results.md`, ADR-0001/0002. Open: 0.6 signed/notarized build, 0.11 search provider, 0.12 distribution |
| 1 | **Done** — `MinieCore` + `MinieTesting` |
| 2 | **In progress** — done: 2.1 CLI/output/exit codes/doctor, 2.2 files & text (list, read, search, info, replace), 2.3 model adapter + respond/summarize, 2.4 chat (temporary conversations), 2.5 Git inspection + review, 2.6 exec, system tools (clock, dates, computer, locale), chat agent + worker + recursive extraction subagents with compact typed messages and a context-monitor harness (ADR-0004, ADR-0005); agent file changes (create/folder/move/copy/replace) and approved commands; thinker task, pluggable chat agent (`ChatSession`) and worker-rooted headless runs (ADR-0006); typed boundaries and one-responsibility files (ADR-0007). Command classifier with read-only commands sandboxed by `sandbox-exec`, shell lines, per-call timeouts, web page fetch and Safari rendering (ADR-0010). Open: 2.4 saved conversations in CLI, 2.7 search (blocked on provider), 2.8 planner + `inspect`, `swift-argument-parser` (hand-written parser for now) |
| 3+ | Not started |

Tests: 265 passing (clean under Thread Sanitizer). Acceptance scenarios covered: A01–A08, A11 (automated) and A09 (manually verified; JSON/JSONL + piped stdin). A10, A12 (CLI+app), A13–A15 pending.

Toolchain note: with only the Command Line Tools and a macOS 27 deployment target, SwiftPM omits the swift-testing macro plugin path; `Package.swift` adds it for test targets only when CLT is the selected developer dir.

---

## 0. Guiding decisions (apply everywhere)

| Decision | Choice | Spec basis |
|---|---|---|
| Build system | One SwiftPM package (`Package.swift`) for all shared code + CLI; Xcode project in `Apps/MinieMac` references the local package | §25 |
| Language mode | Swift 6 language mode, strict concurrency, `Sendable` everywhere in Core | §8 |
| Min platform | `.macOS("27.0")` | header |
| Third-party deps | `swift-argument-parser` (CLI) only at start. SQLite via system `SQLite3` module (no GRDB). YAML/TOML libraries deferred until a feature needs them, version-pinned | §16 |
| Module rule | `MinieCore` imports only Foundation + SQLite3. No `FoundationModels`, AppKit, or process types in Core's public API | §8 |
| Domain naming | `MinieTask`, never `Task`; `Conversation` / `Session` per §9 | §9 |
| Testing | Swift Testing (`import Testing`); fake model/tool/store/clock in `MinieTesting` test-support target | §27.3 |
| Time | Inject a `MonotonicClock` protocol (`ContinuousClock` in prod, manual clock in tests) so deadline/budget tests are deterministic | §11.2 |
| Decisions log | `Documentation/decisions/NNNN-title.md` (ADR style) for every "SHOULD" deviation and every Phase 0 finding | §SHOULD rule |

---

## Phase 0 — Platform spike (feasibility gate)

Goal: prove or disprove the platform assumptions before building on them. Output is **measurements and ADRs**, not product code. Throwaway code lives in `Spikes/` and is deleted or promoted later.

| # | Experiment | What to record |
|---|---|---|
| 0.1 | Model availability: `SystemLanguageModel.default.availability` and each unavailability reason; toggling Apple Intelligence off/on mid-process | Reason enum → Minie `CapabilityState` mapping; whether readiness changes are observable |
| 0.2 | **Explicit on-device selection** — confirm the API that pins the on-device model and that no path silently routes to Private Cloud Compute (R1) | ADR-0001: how `MinieModels` guarantees local-only |
| 0.3 | Context capacity & token accounting APIs (R1) | Actual context size, token-count call cost, how instructions/schemas count |
| 0.4 | Guided generation with `@Generable`: nested structs, enums, arrays, optionals; failure modes on invalid output | Schema limits → shape of planner / tool-call schemas |
| 0.5 | Streaming (`streamResponse`) + Swift `Task` cancellation: does generation actually stop? latency to stop? late snapshots? | Cancellation latency p50/p95; need for "discard late output" guard |
| 0.6 | **Standalone signed CLI model access**: ad-hoc signed, Developer ID signed + Hardened Runtime, notarized; run from Terminal with app closed | Required entitlements; blocker if CLI cannot access the model (A15) |
| 0.7 | Concurrency: two sessions generating at once; overlapping `respond` on one session; model-busy error shape | Confirms §17 ceilings (1 generation default, ≤3 opt-in) |
| 0.8 | Explicit tool loop: model emits a typed `ToolCallProposal` via guided generation vs native `Tool` protocol; count continuations | ADR-0002: use explicit loop (spec §12 default) and how to count native continuations if ever adopted |
| 0.9 | Memory / thermal / first-token latency on lowest supported device + current device, cold/warm | Numeric thresholds for §17 and §26 |
| 0.10 | Process control: `posix_spawn` with new process group, `killpg` SIGTERM → 2 s → SIGKILL, escaped-descendant detection | Shell cancellation design (§11.3) |
| 0.11 | Search provider selection: evaluate ≥2 candidates (e.g. Brave Search API, Kagi, self-hosted SearXNG) for terms, credential setup, result shape, rate limits | ADR-0003: chosen provider + fixture format |
| 0.12 | Distribution: Developer ID, notarization pipeline, CLI install location (`/usr/local/bin` symlink into app bundle vs pkg) | ADR-0004 |

**Exit gate:** ADRs 0001–0004 written; `Documentation/phase0-results.md` records SDK/OS/hardware/locales tested, conservative limits, and numeric latency/quality thresholds; blockers resolved or documented.

**Highest risk:** 0.2 and 0.6. If a signed standalone CLI cannot reach the on-device model, the "no daemon" rule (§6.3, §24) must be revisited before Phase 1 — escalate immediately.

---

## Phase 1 — Core vertical slice (no real model, no real tools)

Goal: a deterministic task runs, streams events, respects budgets and permissions, and cancels — all through the public runtime API, tested with fakes.

### 1.1 Package skeleton

```
Package.swift
Sources/MinieCore/
  Domain/        IDs.swift, Conversation.swift, Session.swift, MinieTask.swift,
                 TaskResult.swift, TaskFailure.swift, SourceReference.swift,
                 Artifact.swift, Effects.swift, Capability.swift
  Execution/     Dispatcher.swift (actor), TaskGraph.swift, Admission.swift,
                 BudgetLedger.swift, ExecutionBudget.swift, Retry.swift, Cancellation.swift
  Permissions/   PermissionEngine.swift, Grant.swift, Policy.swift, NetworkPolicy.swift
  Events/        Event.swift, EventStream.swift (bounded, coalescing), ResultSink.swift
  Context/       ContextReference.swift, ContextBuilder.swift, ContentStore.swift
  Storage/       Store.swift (protocol), SQLiteStore.swift, Migrations.swift, Leases.swift
  Interfaces/    ModelClient.swift, ToolProtocol.swift, ToolRegistry.swift, Clock.swift
Sources/MinieTesting/   FakeModel, FakeTool, ManualClock, InMemoryStore
Tests/MinieCoreTests/
```

### 1.2 Domain types (§§9, 11, 13, 18)
- Typed IDs (`SessionID`, `TaskID`, `ToolResultID`, `ArtifactID`, `PermissionRequestID`, …) as `struct` wrappers over UUID.
- `MinieTask`, `TaskState` (pending / running / waitingForPermission / waitingForChildren / finished), `CompletionStatus`, `TaskResult`, `TaskFailure` with **all 18 required codes** and a `RecoveryClass`.
- `ToolEffects` as an option-set-like struct over the six effect dimensions (§19) plus `unknown` → treated as privileged.
- `SourceReference` with identity, locator, retrieval time, digest/revision.
- `EffectRecord` (applied / notApplied / unknown).

### 1.3 Dispatcher (§11)
- `actor Dispatcher` owns sessions, task tree, ready queue (interactive > background with aging to prevent starvation).
- **Plan validation** (`TaskGraph.validate`): unique IDs, one parent, depth ≤ 4, ≤ 8 children, DAG over explicit deps **plus implicit parent→child waits**, no cross-session edges, no dependency on ancestor. Run on full plans and on dynamic additions.
- **Admission** reserves counters atomically in `BudgetLedger` (tasks, generations, tool calls, retries) — session-owned counters, children draw from same ledger; min-of-applicable limits.
- Concurrency slots: 1 model generation, 4 read-only tools, 1 mutation; waiting states release slots.
- Deadline: monotonic, includes queueing, pauses only while whole session waits for permission.
- Dependency semantics: required vs optional; `dependencyFailed`; missing-input warnings.
- Retries: same `TaskID`, attempt counter, max 2 retries, only for transient + safely repeatable.
- Cancellation: stop admission → invalidate pending approvals → cancel owned Swift tasks → await stop → emit exactly one terminal result.
- Long work never runs on the actor: tool/model calls are awaited in child tasks that report back.

### 1.4 Permission engine (§19, §21)
- Evaluation order exactly as §19: platform → hard prohibitions → canonical args/effects → matching unexpired grant → ask / `permissionRequired`. Deny overrides allow.
- `Grant` binds tool, effects, normalized arg pattern, scope (workspace/repo/host), lifetime (once/session/persistent).
- `SessionPolicy` = captured effective settings (depth profile, network scope+consent, read-only, offline, resource profile). Can only tighten mid-session.
- `PermissionPrompter` protocol — CLI and app implement it; noninteractive implementation returns `permissionRequired` immediately. Approval timeout 5 min.

### 1.5 Events (§10.2)
- `Event { schemaVersion, sessionID, sequence, timestamp, type, taskID?, toolID?, payload }`.
- Bounded buffer with backpressure; progress events coalescible; permission and final-result events never dropped.
- Output deltas flagged `provisional` until validation.

### 1.6 Storage (§10.1)
- `Store` protocol; `SQLiteStore` with WAL, migrations table, schema version.
- Tables: conversations, messages, facts (with provenance), sessions, results (idempotent by session ID), artifacts (metadata; payloads in artifact dir), grants, leases.
- Conversation ownership lease with expiry + crash recovery; `interrupted` marking on startup.
- Content store for large inputs (by digest) with 32 MiB per-session quota.

### 1.7 Tests (gate)
- State machine: legal/illegal transitions, terminal immutability, parent can't finish with active children.
- Graph validation: cycles, ancestor deps, implicit parent-wait deadlocks.
- Budget: concurrent admission races, retries counted, children can't get fresh allowance, deadline with manual clock.
- Cancellation: nested tree cancel → exactly one final result, late fake-model output discarded.
- Permissions: order, deny-overrides, noninteractive, scope canonicalization.
- Store: migrations, lease contention between two `SQLiteStore` instances on one file, idempotent result write.

**Exit gate (§28):** deterministic fake task executes and cancels via public API; state and budget tests pass.

---

## Phase 2 — CLI and capability slices

Build in this order; each slice is merged only with its tests and acceptance scenario(s).

### 2.1 CLI shell, output, exit codes — *deterministic first*
- `Sources/MinieCLI/` with `swift-argument-parser`; commands from §6.1 table stubbed.
- Global options: `--format text|markdown|json|jsonl`, `--profile`, `--offline`, `--read-only`, `--non-interactive`.
- Renderers: text/markdown stream to stdout; progress to stderr; JSON = one final versioned object; JSONL = events + one final result. No escapes in machine formats.
- Stdin: bounded read as input data; TTY detection for prompts (`/dev/tty`), never read approvals from stdin.
- Exit code mapping (§6.1) from final `CompletionStatus` + failure codes; SIGINT → 130, SIGTERM → 143; `SIGPIPE`/EPIPE cancels session.
- Lazy runtime composition: `--help`/`--version` must not touch Core init (target < 50 ms).
- `minie doctor` (deterministic): OS, arch, chip, model availability reason, locale, signing state, config validity, Git, search config, network policy. No secrets.
- **Tests:** A09 (JSON/JSONL + piped stdin, no hang).

### 2.2 Files & text tools (`MinieTools/Files`, `MinieTools/Text`)
- Path canonicalization + scope check at grant time **and** at use (symlink escape tests).
- Ops: metadata, list, bounded read (256 KiB cap, truncation metadata, continuation), path/content search, write with preimage digest + atomic replace, patch apply, copy/move/rename, compare, permissions inspect. Delete separate + destructive (implement type only; release later).
- Text: exact/regex replace, line extract/insert, unified diff generation/apply, encoding detection, newline normalization, JSON/plist parsing.
- Mutation protocol (§18.4) implemented once in Core (`MutationCoordinator`) and reused by every mutating tool.
- Inventory: ignore `.gitignore`d paths, build/cache dirs, binaries; bounded depth/count/symlinks; report omissions.
- CLI: `minie files list`, `minie text replace`.
- **Tests:** A06 (patch approval then external edit → conflict, patch retained), A04 (oversized read).

### 2.3 Model adapter + single-call path (`MinieModels`)
- `AppleModelClient: ModelClient` — explicit on-device selection (ADR-0001), availability → `CapabilityState`, streaming, cancellation guard, token budgeting with 25 % output reserve.
- Prompt templates versioned (`PromptTemplate(id:version:)`); `@Generable` schemas live here and map to Core types.
- Deterministic intent router first (subcommand / heuristics), model intent classifier only when needed (§7.3).
- `ContextBuilder` resolves `ContextReference`s into selected content within budget; compaction steps from §13 in order; typed failure `contextTooLarge` if still too big.
- `minie "request"`, `minie run`, `minie summarize PATH` (chunk → extract → synthesize with source refs).
- Untrusted-content framing in prompts (data vs instructions) + redaction of credentials before context.
- **Tests:** A01 (model unavailable → deterministic paths still work), A02 (offline summary, assert zero network via injected URLSession guard), A04, A05 (injection in file content triggers no tool call).

### 2.4 Chat + conversations
- `minie chat` REPL: one session per turn, streaming, Ctrl-C cancels the turn not the chat, `/reset`, `/save`, `/exit`, file/dir references (`@path`).
- Temporary vs saved conversations; structured facts replace old turns in model context; visible history untouched.
- Storage quota handling (ask to prune/export).

### 2.5 Git inspection (`MinieTools/Git`)
- Discover `git` executable; optional capability.
- Hardened invocation: `-c core.pager=cat`, `--no-ext-diff`, `--no-textconv`, `GIT_CONFIG_NOSYSTEM`, disabled hooks/fsmonitor, `GIT_TERMINAL_PROMPT=0`, minimal env.
- Ops: discover, status (porcelain v2), branches, log, diff, staged diff, changed files, blame, cat-file, remotes, worktrees, submodules — read-only only.
- Source references by object ID.
- CLI: `minie git status`, `minie review` (staged and unstaged separately, list untracked without reading them).

### 2.6 Shell / exec (`MinieTools/Shell`)
- `posix_spawn` with own process group, argv array only, cwd, env overrides on top of minimal env, streaming stdout/stderr with 1 MiB capture cap, 60 s default timeout, SIGTERM → 2 s → SIGKILL on the group.
- `sh -c` is a separate privileged operation.
- Approval display: resolved executable, args, cwd, env overrides, timeout, capture limit, "effects not confined by cwd".
- Blocked in `--offline` or `--read-only` (§19).
- `minie exec -- PROGRAM ARG...`; child exit code in result, nonzero → Minie 5.
- **Tests:** A07 (cancel during tool/child), A08 (timeout after possible mutation → `effectUnknown`, no replay), A11 (offline+read-only+thorough: shell blocked, typed reads work).

### 2.7 Search & HTTP (`MinieTools/Network`)
- `NetworkGate` wraps `URLSession`: HTTPS default, per-redirect policy check via delegate, strip cross-origin credentials, block private/local ranges unless scoped, size/decompression/timeout limits.
- `SearchProvider` protocol + chosen provider (ADR-0003) + `FixtureSearchProvider`. Credential in Keychain.
- Search-only scope = provider endpoint only; page fetch needs domain permission.
- HTML → readable text extraction outside the model (native `NSAttributedString` HTML import or a small tokenizer; decide in ADR), PDF via PDFKit.
- Disclosure check: queries derived from private content require separate authorization.
- `minie search "query"` works without the model.
- **Tests:** A10 (search-only + redirect denied before request), A14 (real provider smoke test, gated behind env credential; fixture in CI).

### 2.8 Planner, subagents, small DAGs
- Agent definitions for the eight logical roles (§12) as data + templates; planner has no tools and emits a typed `PlanProposal`.
- Explicit tool loop: model → `ToolCallProposal` → dispatcher (permission, budget) → result → model; every round counted.
- `minie inspect [PATH]`: inventory → file selection → per-file extraction tasks (serialized generation) → synthesis with sources.
- **Tests:** A03 (multi-file DAG within counters, failing child doesn't deadlock parent).

**Exit gate:** A01–A11 and A14 pass as CLI integration tests; every mutation has a permission + precondition path.

---

## Phase 3 — Native macOS app (requires Xcode)

- `Apps/MinieMac/MinieMac.xcodeproj` depending on the local package (Core, Models, Tools only).
- `RuntimeHost` (`@Observable`) composes the same runtime; SwiftUI views consume the same `Event` stream and implement `PermissionPrompter` as a sheet.
- Views: chat with streaming + provisional marking, conversation sidebar (saved/temporary), attachments via drag and drop / file importer, task progress table (§22), source inspector, artifact list, settings (network/policy/grants/revocation, search credential), diagnostics (reuses doctor model).
- Lease handling: opening a conversation owned by the CLI → read-only or fork (A12).
- Hardened Runtime, Developer ID signing; no App Sandbox for the full edition (§24).
- **Tests:** A12 (app + CLI same conversation), A13 (parity checklist; UI tests for attach/stream/cancel/approve/sources/history/diagnostics).
- **Gate:** no execution or permission logic in app target (enforce by code review + the app target not importing anything but public Core API).

---

## Phase 4 — Release hardening

- Failure injection harness (fake tools that time out after applying, crash mid-mutation, emit oversized output, model-busy, refusal).
- Crash recovery tests: kill process mid-session → restart → `interrupted`, no replay (A12).
- Model evaluation suite `Tests/Evaluations/` (not unit tests): workflows from §26, records OS/hardware/locale/template version; compare against Phase 0 thresholds.
- Security tests: prompt injection corpus (files, web pages, Git commit messages), path/symlink escapes, redirect/SSRF, secret redaction in logs/queries.
- Performance: startup, first progress, first useful output, cancellation latency, peak memory, energy (Instruments), p50/p95 on two devices (A15).
- Signing + notarization pipeline, installer/pkg, Homebrew tap formula.

**Gate:** all A01–A15 and numeric thresholds pass.

---

## Phases 5–6 — Later scope (plan only, not scheduled)

- **5 Mobile prototype:** iOS/iPadOS app target reusing Core + Models + a subset of Tools behind `#if os(...)` / availability; Share extension, App Intents, Vision/PDF, speech. Publish capability matrix.
- **6 Advanced:** Git mutation (staging/branch/commit with HEAD/index preconditions + cross-process repo lock), destructive tools, WebKit browser adapter with isolated data stores, repository indexing, ACP adapter (pin protocol version first), opt-in handoff.
- Keep Core free of anything that would block these (checked each phase by building Core for iOS in CI once Phase 1 lands).

---

## Cross-cutting tracks

| Track | Starts | Notes |
|---|---|---|
| CI | Phase 1 | `swift build`, `swift test`, strict-concurrency warnings as errors; iOS build of Core from Phase 1; model-dependent tests skipped when model unavailable |
| Acceptance scenario suite | Phase 2.1 | `Tests/AcceptanceTests/A01…A15`, each maps to a spec row; fakes by default, live flag for model/search |
| Observability | Phase 1 | `OSLog` subsystems per module; trace records per §22; raw prompts only behind explicit debug flag |
| Documentation | Phase 0 | ADRs, event/result JSON schema (versioned) in `Documentation/protocol/`, capability matrix |

---

## Suggested first week of work

1. Phase 0 spikes 0.1–0.6 (model access, local-only guarantee, streaming/cancel, signed CLI). These can invalidate architecture decisions — do them before anything else.
2. In parallel: `Package.swift` skeleton, `MinieCore` domain types, `TaskFailure` codes, `Event` schema — these are pure Swift and independent of spike outcomes.
3. Dispatcher + budget ledger + graph validation with fake model/tools and a manual clock.

## Open questions for the owner

1. **Search provider** — any preference or existing API key (Brave / Kagi / SearXNG / other)? Needed for 0.11 and A14.
2. **Apple Developer account** — available for Developer ID signing and notarization? Required for 0.6 and A15.
3. **Test hardware** — which Mac is the "lowest supported device" for §17 measurements?
4. **Third-party deps** — is `swift-argument-parser` acceptable, or should the CLI parser be hand-written to stay dependency-free?
