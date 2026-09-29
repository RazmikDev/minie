# ADR-0007: Typed boundaries and one responsibility per file

**Status:** Accepted (Phase 2, 2026-09-28). Refactor of the code written under ADR-0004 to ADR-0006; no behavior
change except where noted.

**Amended by ADR-0012:** the files live in `MinieActors`, one folder per actor, and the guided output types and
prompts sit with the actor that uses them.

## Context
The roles of ADR-0006 worked, but the code that implemented them had grown in place: a 976-line `Agent`
namespace held the worker loop, tool dispatch, path repair, rendering and term extraction; `Handlers.swift`
mixed the headless root with nine unrelated commands; the dispatcher actor carried deadline accounting,
approvals and child scheduling in one 600-line file; and the model's guided output, the chat agent's result and
the tools' file kinds crossed component boundaries as JSON read by string key. Path canonicalization existed in
five places, the report rendering in three.

## Decision
- **Guided generations decode into typed values.** Every structured generation has a `Codable` type next to its
  schema (`Guided.swift`: `StepDecision`, `ThinkerVerdict`, `PlanOutput`, `ExtractOutput`). Missing fields take
  declared defaults (`@Default`, Core); a malformed element in a list is dropped instead of discarding the whole
  answer (`LossyArray`, Core). No handler reads model JSON by key.
- **Every message between components is a type.** `ToolCall.tool` is the `AgentTool` enum, which also carries
  the call signature and usage text the prompt's tool list and the schema's choices are built from. Roots return
  a `Reply` (`reply`, `memory`, `report`); the CLI and `ChatSession` decode it with `ResultValue.decoded`.
  `ExecSummary`, `GitStatusHandler.Input` and `ReviewDiffHandler.Input` replace ad-hoc dictionaries. Tools
  report `FileKind` (file, directory, symlink, other) and `ProcessStream` (stdout, stderr) instead of strings;
  the JSON text is unchanged except that file info now says `directory` where it said `folder`.
- **One responsibility per file.** Core: `Dispatcher` keeps admission and finalization; children, deadline
  (`DeadlineAccount`) and permissions live in extensions; `SessionState`, `OrderedEmitter`, `PermissionEngine`,
  `CanonicalPath`, `ProcessOwner` and `ContentDigest` have their own files. Workflows: `WorkerRun` is the loop,
  `Scratchpad` the working memory and report builder, `Grounding` the deterministic orientation, `ToolRunner` the
  dispatch of one call, `ObservationText` the rendering of tool output for the model, `Subagents` the extraction
  and sub-worker children, `RoutingRules` the thinker's lexical rules, `RootTurn` what the chat and headless roots
  share, `Reports` the three renderings of a `WorkReport` over one fitting routine. Commands are grouped by
  capability (`Summarize`, `FileCommands` with a generic `ToolHandler`, `GitCommands`, `ExecCommand`). CLI:
  `CLIRuntime` composes the process, `EventRenderer` routes events, `ThinkingLog` and `ResultRendering` format.
- **Shared helpers live in the lowest layer that needs them.** `CanonicalPath` (Core) is the only path
  canonicalization; `[SourceReference].deduplicated()` (Core) the only source dedupe; `TaskContext.contextSize()`
  the only context-size lookup; `String.prefixBytes`/`clipped(to:)` (Workflows) the only byte clipping;
  `GitStatus.summary(repository:)` (Tools) the only status rendering.

## Consequences
- Adding a tool means one enum case with its signature and usage; the schema, prompt and dispatch follow.
- A wire message gains a field by declaring it with `@Default`; old encodings still decode.
- Dead routing helpers (`isFileRequest`, `refersBack`), the unused `stepSchema` and the Thinker-only test seams
  were removed; tests target `RoutingRules`, `ToolRunner`, `Scratchpad`, `ChatContext` and `ThinkingLog`.
- `ExecTool.Arguments.streamOutput` (default on) became `quiet` (default off), so the field takes a default.
- `SessionRequest.interface` for `minie chat` is now `chat` (it was `cli` while the session facts said "chat
  session"); the `sessionStarted` event and the stored request record carry the new value.
- The thinker's prompt lists its quick tools from `AgentTool.callSignature` instead of a hand-written line.
