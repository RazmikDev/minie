# ADR-0003: Separate `MinieWorkflows` module for task handlers and prompts

**Status:** Accepted (Phase 2)

**Superseded by ADR-0012:** the module is `MinieActors`, one folder per actor; no workflow handlers are left.

## Context
Spec §8 lists agent definitions and prompts under `MinieModels` (which depends on Foundation Models) and tools under
`MinieTools`. Workflow handlers such as summarize and review need both tools and the model, and depending on
`MinieModels` from `MinieTools` or vice versa would break the one-way dependency rule.

## Decision
- `MinieModels` contains only the Apple adapter (`AppleModelClient`) and SDK schema mapping.
- `MinieWorkflows` (depends on Core + Tools) contains task handlers and versioned prompt templates. It reaches the
  model only through Core's `ModelClient` protocol, so it has no Foundation Models dependency and is fully testable
  with `FakeModel`.
- Interfaces (CLI, later app) compose Core + Models + Tools + Workflows.

## Consequences
Deviation from §8's table: prompts live next to the handlers that use them rather than in `MinieModels`.
Shared code still never depends on AppKit, shell or Git solely for conversation/model features.
