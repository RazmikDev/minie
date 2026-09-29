# ADR-0004: Reason–act agent with parallel read-only tool calls

**Status:** Accepted (Phase 2)

**Amended by ADR-0007:** `Agent` is now `WorkerRun` (loop), `Scratchpad` (memory and report), `Grounding`, `ToolRunner` and `Subagents`; the tool vocabulary is `AgentTool`.

**Renamed by ADR-0012:** the loop is `WorkerActor`, `Subagents` is `ChildActors`, and the tool vocabulary is `ActorTool`.

## Context
File, repository and system questions often need several lookups, some dependent on earlier results
(consecutive) and some independent (parallel). Spec §12 requires every model-proposed call to cross the
dispatcher's permission, budget, cancellation and serialization gates, and forbids tool callbacks that bypass it.

## Decision
- `Agent` (MinieWorkflows) runs up to 5 rounds. Each round is one guided generation returning
  `{thought, action: call_tools|answer, calls: [≤3 {tool, path, query}]}` (ADR-0002 dynamic schema).
- The calls of a round run concurrently in a task group through `TaskContext.invoke`; the dispatcher's
  read-only slot pool (4) bounds concurrency. Observations go back in a bounded scratchpad; the oldest are
  compacted first. The final answer is a separate streamed generation.
- The thought is a short, user-visible progress line, not hidden reasoning.
- Tools are read-only: files (list/read/search/info), Git (status/diff/log), system facts.
- Deterministic grounding precedes round 1: current-folder listing, search for names/phrases the request
  spells out, and a read of a found definition. Model-proposed paths are repaired (current-folder name,
  trailing components) and missing paths fail without a permission prompt.
- Approvals are serialized (one prompt at a time); after waiting, grants are re-evaluated, so a sibling
  call's session grant is reused. Session/persistent approval of a pure read covers reads in that folder.
- The deadline never pauses while a generation or tool call is in flight.

## Consequences
Multi-step questions cost 2–5 generations (≈3–12 s). Instant allows one round. Mutating tools (edits, exec)
are not exposed to the agent yet; adding them requires per-call approval and mutation-protocol support.
