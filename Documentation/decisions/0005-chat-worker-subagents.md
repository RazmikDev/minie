# ADR-0005: Chat agent, worker, and recursive subagents with compact typed messages

**Status:** Accepted (Phase 2). Refines ADR-0004.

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
