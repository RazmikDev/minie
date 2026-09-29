# ADR-0005: Chat agent, worker, and recursive subagents with compact typed messages

**Status:** Accepted (Phase 2). Refines ADR-0004. Roles split further by ADR-0006 (thinker, pluggable chat, headless root).

**Amended by ADR-0007:** the guided outputs decode into typed values (`WorkerStep`, `ThinkerVerdict`, `ExtractOutput`, `PlanOutput`) and the chat result is the typed `Reply`.

**Renamed by ADR-0012:** the extraction subagent is `ExtractorActor`, started through `ChildActors`; the chat and the worker are
`ChatActor` and `WorkerActor`.

## Context
The on-device model has an 8K-token window. Mixing conversation, tool output and reasoning in one context wastes
it: raw file contents crowd out the conversation, and chat history distracts tool selection.

## Decision
- **Chat agent** (`respond` task, depth 0): the human loop. Context = recent turns + compact memory of earlier work
  + date/locale facts. Never sees raw tool output. Answers directly, or delegates: a first message is used as the
  goal; follow-ups are rewritten into a self-contained brief (one small generation). Replies from the report.
- **Worker** (`worker` child task): context = the `WorkRequest` only. Grounding, then reason–act rounds with
  parallel read-only calls; changes and commands in order, each approved. Returns a `WorkReport`.
- **Extraction subagents** (`worker.extract` child tasks): an output above 1.2 KB is condensed in a fresh context
  into ≤8 facts with line numbers (guided generation). Text larger than one extractor window is split across
  child extractors and merged (recursion, bounded by depth 4 and the session budget).
- **Context monitor**: when the worker's scratchpad passes 70 % of its budget, the harness asks the model to plan
  the unresolved rest as ≤3 subtasks, queued as child workers with fresh contexts; the worker model can also
  choose `split`. Sub-worker reports return as compact facts.
- **Messages** are Codable task inputs/outputs, rendered as one-line records between agents
  (`G` goal, `W` context, `F` fact `@source`, `C` change, `P` problem, `S` status). The chat reply prompt — the
  human boundary — uses a labeled rendering, because the small model misread single-letter records there.
- The dispatcher is the queue: every agent and subagent is an admitted task sharing the session's counters, depth
  and fan-out limits, concurrency slots, approvals and cancellation. Subagents run only when the remaining budget
  pays for them and still leaves a decision and the reply; otherwise outputs are clipped as before.

## Consequences
The chat context stays small across long conversations; large files are read far beyond the scratchpad size.
Cost: extra generations (typically 3–7 per delegated turn, ≈5–15 s). Instant allows one worker round and no
subagents. Chat memory is per process (temporary conversations) until saved conversations land.

## Refinements (2026-09-28)

Review of the loop against real transcripts led to these changes; ADR-0004 and the decision above stand.

- **Routing in two tiers.** Paths, file names, known folders and unambiguous words ("repo", "staged") route
  directly. Generic hints ("class", "command", "create", "tests") cost one tiny guided decision (`chat.route`)
  that sees the current folder's name and top-level entries; under Instant they route directly as before. The
  previous-turn lookback is gone: a follow-up without file words inherits only a hint, and only when it refers
  back ("its", "that"), so "thanks" after a file question costs one generation.
- **The worker's conclusion survives.** When the model chooses `answer`, its thought is the conclusion
  (`A` record, "Conclusion:" in the reply prompt). Synthesis happens where the evidence is; the chat agent
  rewrites it for the user.
- **Grounding stays out of the report.** The orientation listing is scratchpad only, unless the goal asks about a
  folder's contents or nothing else was found. Raw findings are clipped at the condense threshold (1.2 KB), not
  600 bytes. Commands are reported under `R`/"Ran", separate from file changes. Status is `failed` when nothing
  was found, and every early stop (full memory, repeated call, unparseable step) is a warning.
- **Extraction failures are visible.** A failed or "nothing relevant" extraction keeps the beginning of the text
  as a raw finding and emits `extractionFailed`; a splitting extractor whose parts all fail fails itself.
- **Bounded continuation for reads.** `read_file(path, "from line N")` continues a truncated read; the truncation
  note names the next line.
- **Change intent and change tools.** Questions that merely contain a change verb ("how do I run the tests?") no
  longer grant change intent; polite imperatives ("can you create …") do. The decision schema and tool list omit
  the file-change tools when no change was asked for. A file proposed without content is written in its own
  generation (`worker.content`, 1 500 tokens), and the approval prompt shows that text (`PermissionRequest.preview`).
- **Chat context budget.** The reply prompt keeps the 25 % output reserve: the report is fixed, memory and then
  history give way. Memory is stored in the labeled form the reply prompt reads. The brief runs only for
  messages that refer back and carries the user's own words as a `W` line.
- **Progress is a persistent log** (one dim line per step) rather than a single overwritten line, and the
  `answer` thought is shown.
