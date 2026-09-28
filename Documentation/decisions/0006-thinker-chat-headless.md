# ADR-0006: Thinker, pluggable chat agent, worker as the root of headless runs

**Status:** Accepted (Phase 2, 2026-09-28). Refines ADR-0005.

## Context
ADR-0005 made the chat agent the root of every session: `minie "request"` and `minie chat` both ran the `respond`
task, which held the conversation, decided by keyword lists whether a message needed tools, built the worker's
`WorkRequest`, and rewrote the report for the user. Three problems followed:

- Headless runs paid for the chat layer (environment, brief, a second reply generation) although there is no
  conversation to keep.
- The decision whether to act at all, and what the worker should do, was spread over the chat handler and the
  worker file (`Agent.isFileRequest` lived with the worker but was called only by chat).
- Conversation state (turns, memory) lived in the CLI loop, so nothing could swap the chat layer out.

Most interactions do not lead to actions. That decision deserves its own place, and it should cost nothing in
the common case.

## Decision
Three roles, each a dispatcher task with its own context (spec §12: short-lived, typed input and output):

- **Thinker** (`think`, `ThinkHandler`): intent classifier and planner. Input `ThinkRequest` (the root's compact
  history and memory, `forceAct`); output `Decision` (`respond` or `act` with a ready `WorkRequest`, plus a short
  `reason`). It has no tools beyond one deterministic listing of the current folder. Rules first (paths, file
  names, unambiguous words, session questions); the model only for weak hints (`think.route`) and for rewriting
  follow-ups into self-contained goals (`think.brief`). Identifier-only routing still sets `requireMatches`, and
  the worker's `notApplicable` makes the root answer directly.
- **Worker** (`worker`, unchanged loop): the one that does the job, with extraction subagents and sub-workers
  (ADR-0005). It is now reachable without the chat agent.
- **Chat agent** (`chat`, `ChatHandler`): the human-facing layer only. It trims history, gathers environment
  facts, asks the thinker, runs the worker when told to, and rewrites the report for the conversation
  (`chat.reply`). `ChatSession` (history + memory, bounded) is what an interface keeps between turns and hands in
  as `ChatHandler.Input`; the terminal chat owns one, a later app owns one per conversation.

**Headless root** (`respond`, `RespondHandler`, for `minie "request"`): thinker → direct answer, or thinker →
worker → the report shown as is (`WorkReport.forDisplay`: conclusion, changes, commands, problems, findings). No
chat generation; the worker's own conclusion (the `A` record) is the answer. `--agent` forces the worker.

Shared delegation lives in `Delegation` (`think`, `work`) so both roots use the child tasks the same way.

## Consequences
- A headless request that needs tools costs one generation less than before; one that needs none costs the same
  single generation. Chat turns are unchanged in cost (the thinker is one extra admitted task, no extra model call).
- The task tree names the roles: `chat` or `respond` → `think` → `worker` → `worker.extract`. Tests target roles
  directly (`ThinkerTests`).
- Template IDs moved with their owner: `chat.route` → `think.route`, `chat.brief` → `think.brief`.
- Open: a `clarify` decision (ask the user before acting) is a natural third kind once the thinker has a prompt
  and a UI path for it; the thinker does not yet choose tool families for the worker.
