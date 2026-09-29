# ADR-0008: Local agents: chat → thinker → worker, and a tools selector

**Status:** Accepted (Phase 2, 2026-09-29). Supersedes the headless root and the thinker's own tool calls of
ADR-0006; refines ADR-0005.

**Superseded in part by ADR-0011:** the thinker's wording rules, the per-group picks with lexical group candidates,
the tool review, the up-front split and the identifier check are gone. The thinker decides every message with the
model, in passes, the selector is one pick, and the worker's model chooses to split.

**Amended by ADR-0012:** `LocalAgent` and its subclasses are `LocalActor`, `ChatActor`, `ThinkerActor`, `WorkerActor`
and `ToolsSelectorActor`; the extractor is `ExtractorActor`, and one `ActorHandler` runs them all.

## Context
ADR-0006 split the roles but left two entry points (`chat` interactively, `respond` headless) and let the thinker
both decide and choose tools in one prompt. Replays showed a small model choosing among eighteen tools at once
(stray searches for tool names, calls outside the workspace, a one-file create split into racing sub-workers)
and the headless path answering differently from chat. The intended shape is one path for every message, with
each role doing one thing and every role backed by the local model.

## Decision
- **One superclass.** `LocalAgent` owns the model interaction: text and guided generation (a failed generation
  is `nil`, never an action), budget checks, labeled progress, and delegation to another agent as a child task.
  `ChatAgent`, `ThinkerAgent`, `WorkerAgent` and `ToolsSelector` subclass it. Each runs inside its own dispatcher
  task, so budgets, permissions, approvals and cancellation apply unchanged.
- **Always chat → thinker → worker.** `minie "request"` is a one-turn chat. The chat holds the conversation (the
  interface's `ChatSession`), and each new message makes it ask the thinker.
- **The thinker returns one of three actions, and the chat carries it out.**
  - `respond`: the chat answers from the conversation, the results of earlier work and environment facts.
  - `tools`: the thinker asks the `ToolsSelector` for names, reviews them one by one when there are more than
    two (`think.review`), writes the calls (`think.calls`) and vets them. The chat vets them again, runs them in
    parallel, condenses large outputs and answers from the results. Read-only only.
  - `worker`: the chat hands a self-contained `WorkRequest` to a worker and waits for its report.
  A change request always goes to a worker. Cheap cases are still settled by rules, with no generation.
- **The `ToolsSelector` returns tool names only.** Tools are grouped (files, git, system, commands, changes). The
  groups the query plausibly needs are picked lexically; each is matched by its own guided generation
  (`tools.pick`), all in parallel within the model slots. A group sees only its own tools.
- **The worker solves a task, with sub-workers when it has parts.** It asks the selector for its tools, unless a
  parent passed them. It is offered those plus the file tools. For a task worded as several parts, one guided
  generation (`worker.split`) may split it into two or three sub-workers that run in parallel and inherit the
  tools. Otherwise it grounds and reasons in rounds as before. The mid-run `split` action and the context monitor
  follow the same multi-part rule. Identifier-only routing checks the folder before any generation.
- **One gate for every call.** `CallVetting` refuses these, whoever proposed the call:
  - incomplete arguments or a tool not allowed for the task;
  - vague search text or a tool name as search text;
  - a missing path, or an existing path for a new file;
  - a path outside the workspace that the request does not name as a whole path or distinctive component.
  Git status, log and diff are deduplicated per repository rather than per folder. Rejected calls reach the
  worker's model with the reason, so it can correct them.
- **Replay fixes kept.**
  - `append_text` adds to a file's end with the same snapshot and verify protocol as `replace_text`.
  - Direct answers see the results of earlier work.
  - Git status is shown in words and never condensed.
  - File content is written from findings only, with the file's kind named.
  - "Nothing was changed on the Mac" appears only when a change was asked for.

## Consequences
- The task tree always reads `chat` → `think` (→ `tools.select`) → `worker` (→ `tools.select`, sub-workers,
  `worker.extract`).
- On the Mac replays, the scale is:

  | Path | Generations |
  |---|---|
  | Tools path | 4 |
  | Direct answer after work | 2 |
  | Worker creating a file | 6 to 8 |

  Each worker pays one selection generation per plausible group. Sub-workers pay none.
- The recorded git status trace fell from 9 generations and 21.6 s to 5 and 5.8 s, with one `git_status` call, no
  stray searches and no invented files.
- Removed: `RespondHandler`, `RootTurn`, `Delegation`, the quick worker mode, `WorkRequest.calls`, and the
  per-call matchers of the interim design.
- Open: a `clarify` action; answers still depend on the small model's reading of correct results.
