# ADR-0012: Actors: one module, one handler, typed requests

**Status:** Accepted (Phase 2, 2026-09-30). Supersedes the module of ADR-0003; amends ADR-0007 (file layout) and
ADR-0008 (`LocalAgent` and its subclasses).

## Context
After ADR-0011 and the removal of the direct commands (97fb0f7), `MinieWorkflows` held only the five roles that use
the model and what they share. There were no workflows left, and the code named the roles "agents" while the trace
and the architecture doc called them actors. The structure had grown in place:
- Five near-identical `…Handler` structs each decoded an input and started a role. The extractor was a plain handler
  outside the superclass.
- Delegation was untyped: `delegate(kind, input:, as:)` could pair the wrong kind, input and reply.
- Actor names lived twice, as each role's `role:` string and in the CLI's `EventRenderer.actorName` switch, with
  different rules for a sub-worker.
- The worker, `Subagents.plan` and the extractor called the model directly, past the superclass.
- Files mixed responsibilities. `Guided.swift` and `Prompts.swift` held every role's outputs and prompts;
  `Chat.swift` held a handler, the actor, the context rule and the session. The thinker read the chat's prompt
  budget through `ChatAgent`.

## Decision
- **One module, a folder per actor.** `MinieActors` (Core + Tools) replaces `MinieWorkflows`.
  - `Chat/`, `Thinker/`, `Worker/`, `ToolsSelector/`, `Extractor/`: each actor with its guided output types, its
    prompts (an `extension Prompts`) and its own helpers.
  - `Messages/`: what actors send each other, and how the chat is fitted into a prompt (`ChatContext`).
  - `Calls/`: the tools a model may call (`ActorTool`, `ToolGroup`, `ToolCatalog`) and how a call is vetted, run and
    recorded (`CallVetting`, `ToolRunner`, `Scratchpad`).
  - Top level: `LocalActor`, `ActorHandler`, `Actors` (the registry), `ChildActors` and the prompts' shared core.
- **Actors are named as actors.**
  - `LocalActor` is the superclass of `ChatActor`, `ThinkerActor`, `WorkerActor`, `ToolsSelectorActor` and
    `ExtractorActor`.
  - `ChildActors` starts extractors and sub-workers, and `ActorTool` is the model's tool vocabulary.
  - An actor is a role, not a Swift `actor`: a class used within one task.
  - The task-kind strings are wire identifiers and stay as they were.
- **Typed requests.** `ActorRequest` names the recipient's task kind and the response type: `ChatRequest → Reply`,
  `ThinkRequest → Decision`, `ToolSelectRequest → ToolSelection`, `WorkRequest → WorkReport`,
  `ExtractRequest → Extract`. `LocalActor.delegate(_:key:title:)` and `TaskSpec(request, …)` take both from the
  request, so no actor names another actor's class.
- **One handler.**
  - `TaskActor` declares the request, the name, the retry safety and `run() -> ActorOutcome<Response>`.
  - `ActorHandler<Role>` decodes the request (a task without input carries an empty one), runs the actor and
    records the outcome.
  - `Actors.handlers()` and `Actors.traceName(of:under:)` derive from one list of actors, and the trace takes its
    names and numbered siblings from there.
- **One way to the model.** Only `LocalActor` calls the model. Its `generate` throws, and callers that only need a
  usable output write `try?`. The worker's planning step moved into the worker, so `ChildActors` only starts
  children.
- **Encapsulation, tested.**
  - Each actor's folder is its own. Members used only in their file are private.
  - The public surface is what an interface uses: the chat's kind, request, session, reply and context use, the
    registry, and the tool catalog.
  - `ActorBoundaryTests` fail when an actor's folder names another actor's types or prompts, or when anything but
    `LocalActor` asks the model.

## Consequences
- **Adding an actor** takes a folder with a `TaskActor` subclass, its request's `ActorRequest` conformance, and one
  entry in `Actors.all`. Its handler and trace name follow.
- **Three model-facing changes:**
  - the step template is `worker.step` (it was `agent.step`);
  - the step schema is `WorkerStep` (it was `AgentStep`);
  - the extractor's first line is "You are Minie's extractor", matching the other actors.

  Every other prompt and schema is byte-identical. This was checked by dumping all of them before and after the
  change. The stop warning is `workerStopped`, and `StepKind.agent` is `StepKind.actor`.
- **One behavior change:** a malformed, non-null chat or thinker request now fails its task instead of silently
  becoming an empty one.
- **"agent" stays in two prompt phrases** ("an agent that cannot see the conversation"). There it is plain English
  for whoever reads the goal, and rewording a prompt changes the model's behavior.
- **Tests stay in `MinieToolsTests`.** Suites and files are named after what they test.
