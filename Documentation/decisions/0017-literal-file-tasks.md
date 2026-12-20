# ADR-0017 · Bind explicit file operations to the original request

Proposed in the on-device evaluation, December 2026. Amends [ADR-0011](0011-one-path-think-in-passes.md)
and the worker splitting rules. The dispatcher, approval model and actor boundaries are unchanged.

## Context

On the default Apple model, a correct operation could be lost while generating a goal, selecting
tools, filling arguments, splitting work or rewriting the result. In one run a copy succeeded and a later
attempt found the newly created file. The reply described the copy as a failure. The
[experiment](../on-device-evaluation.md) separates the cost of each approach from the state it produced.

## Decision

- Keep chat, thinker and worker. If a standalone message fully specifies a supported file operation,
  the thinker first requests one of three intents through `think.file`. Agreement lets it reuse
  the original operands. Disagreement or an unusable classification falls back to the full thinker.
  Turns with history start with the full thinker. A model-generated goal cannot supply the operands
  for this shortcut.
- Bind a read-only file search to its match mode, literal and scope. Preserve the resulting paths,
  file references and search limits. For a change the worker needs a positive change decision,
  complete operands and the usual permission checks. Return the observed outcome directly.
- Require exact existing mutation targets throughout the worker. Never use a repaired lookup path
  for a change. Exclude workspace roots, their ancestors and final-component source symlinks.
  Only the original user message can name an outside file mutation target.
- A worker with change intent owns its effects. Only a read-only task can split, at most once.
  Sub-workers cannot change files or run commands classified as mutating. Permission denials and
  failed file changes end the batch and the worker's rounds.
- Report explicit requests for unavailable web search or an offline page fetch before planning.
  A site approved for a supplied URL still follows the web tool's existing policy.

## Trade-offs

The syntax supported by the short path is intentionally narrow. It covers some single-line English
requests with literal operands. It cannot settle ellipsis, arbitrary paraphrases or a sequence of
dependent actions. General planning remains available for them. The shorter path still costs a model
call, and a fallback can add one. Keeping the approval and verified outcome in a single worker gives
up parallelism for changes.

ADR-0011 documents how a collection of keyword exceptions became hard to maintain. New bindings should
consume the entire request, have typed operands and an explicit failure mode, and be tested with
independently written requests plus controls for advice, missing data and refusal. Avoid adding a
route for a single failed replay.
