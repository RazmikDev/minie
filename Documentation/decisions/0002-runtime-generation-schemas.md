# ADR-0002: Runtime generation schemas and explicit tool loop

**Status:** Accepted (Phase 0)

## Context
`@Generable` macros require the FoundationModels macro plugin that ships with Xcode, not the Command Line Tools. Spec §12 keeps framework schemas inside `MinieModels` and requires every tool call to pass through the dispatcher.

## Decision
- Build schemas with `DynamicGenerationSchema` and decode `GeneratedContent` into Core domain types in `MinieModels`.
- Tool use is an explicit loop: the model returns a typed `ToolCallProposal` (dynamic schema); the dispatcher authorizes and executes it; results go into the next bounded prompt. Native `Tool` callbacks are not used in the initial release.
- Plans reference tasks by explicit string IDs, never positional indices.

## Consequences
Builds without Xcode; every model→tool step is counted and permission-checked. `@Generable` may be adopted later behind the same mapping layer.
