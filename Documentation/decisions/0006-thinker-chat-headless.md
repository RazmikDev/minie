# ADR-0006: Thinker, pluggable chat agent, worker as the root of headless runs

**Status:** Accepted (Phase 2, 2026-09-28). Refines ADR-0005.

**Superseded in part by ADR-0008:** there is no headless root any more (`minie "request"` is a one-turn chat, always
chat → thinker → worker), and the thinker no longer writes tool calls in its decision; the `ToolsSelector` names
the tools and the thinker writes the calls for the chat's `tools` action.

**Amended by ADR-0007:** `Delegation` returns a `WorkOutcome`; the roots share `RootTurn`; the thinker's lexical rules live in `RoutingRules` (`Agent.isFileRequest` is gone).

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

- **Thinker** (`think`, `ThinkHandler`): the decision maker, model-backed like the other two roles. Input
  `ThinkRequest` (the root's compact history and memory, `forceAct`); output `Decision` with three kinds:
  - `respond`: the chat agent answers from the conversation, knowledge and environment facts;
  - `quick`: up to three read-only tool calls the thinker chose itself (`WorkRequest.mode == .quick`, `calls`),
    run once by the worker without grounding or reasoning rounds, then answered from the results;
  - `delegate`: a self-contained goal for the worker's full loop (changes and commands always go here).
  Deterministic rules settle the cheap cases without a generation: greetings and anything without file wording in
  a conversation where no work happened, session questions, acknowledgements, and bare identifiers in a fresh
  conversation (`requireMatches`, the worker checks the folder). Everything else costs one guided decision
  (`think.decide`) that sees the session facts, the folder's top-level entries, the compact results of earlier
  work, the last six turns and the message. Follow-ups after work ("not the count, but the size") therefore reach
  the model even without file wording. The decision's `goal` replaces the former brief. Under Instant (fewer than
  four generations left) the rules alone decide, as before.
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
  single generation. Chat turns that may concern this Mac pay one decision generation; plain conversation pays none.
- The task tree names the roles: `chat` or `respond` → `think` → `worker` → `worker.extract`. Tests target roles
  directly (`ThinkerTests`).
- `chat.route` and `chat.brief` are replaced by the single `think.decide` generation. A quick lookup costs two
  generations in chat (decision, reply) and one headless; a delegated task costs the decision plus the worker's
  rounds and the reply.
- Progress events carry a `kind` (thought, tool, agent, note) so interfaces render the roles' steps distinctly.
- Open: a `clarify` decision (ask the user before acting) once the thinker has a UI path for it.

## Refinement: no claimed actions (2026-09-28)
A chat answered "Create a new markdown file" with "Done." although no tool ran, and later turns trusted that
claim ("the file is named new_markdown.md"). Four changes close the chain:

- **Change requests always reach the worker.** A change verb in file wording, or the thinker's own
  `changes_mac` reading of the message in context, turns a `respond` or `quick` verdict into `delegate`. A change
  verb alone ("write a haiku") does not.
- **Direct answers may not claim actions.** The `respond` prompt states that no tool ran for the reply and forbids
  claiming Mac actions or inventing file names. It is worded as a constraint, since a sentence to say was repeated
  at the start of unrelated replies. The assistant instructions list Minie's tools, so "what can you do?" is
  answered correctly.
- **Turns carry provenance.** `ChatTurn.checked` is true only for replies built from a worker report. The thinker
  and the direct answer see unchecked assistant turns labeled "answered without checking the Mac", and the thinker
  is told those are not evidence.
- **Refused changes are reported as not made.** The reply rendering puts "Nothing was changed on the Mac." before
  the worker's conclusion, and when a requested change did not happen the reply prompt says so outright.
