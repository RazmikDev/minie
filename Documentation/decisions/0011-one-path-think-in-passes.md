# ADR-0011: One path for every message, and a decision thought through in passes

**Status:** Accepted (Phase 2, 2026-09-29). Supersedes the wording rules of ADR-0006 and ADR-0008 and the
`ToolsSelector`'s group matching of ADR-0008; refines spec §7.3 and §12.

## Context
By ADR-0008 the harness had grown a different path for many kinds of message. Before the model was asked, lexical
rules settled greetings, acknowledgements, session questions, web addresses, bare identifiers (a worker checked the
folder first and reported `notApplicable`), "strong" and "weak" file words, change verbs with question-word
exceptions, and doubt patterns ("are you sure?"). After the model answered, more rules overrode it: a change verb
in file wording forced a worker, the model's change reading counted only next to a change verb, a doubted answer
was re-routed with a synthesized goal. The `ToolsSelector` chose which tool groups to consult by word lists, the
thinker reviewed selected tools one by one and kept the ones the user's words "named", and the worker split a task
only when its goal contained " and ", ", " or " then ", kept the orientation listing in its report only for
"listing words", and had a whole side path for identifier-only routing.

Each rule fixed one replay. Together they made the harness behave differently depending on what the message was
about, they were the code most often wrong on a new phrasing, and they left the model's decision shallow: one
sentence of thought, then an action the code might overrule anyway.

## Decision
- **One path.** Every message goes chat → thinker → (tools | worker) → reply, and the thinker asks the model for
  every message: a greeting, a haiku and a Git question cost the same decision. `RoutingRules` is deleted. The
  only deterministic work before the decision is gathering context (environment facts, the folder's entries,
  resolved dates); the only deterministic work after it is safety: `CallVetting`, permissions, approvals.
- **The model chooses the response strategy.** `think.decide` returns `needs`, `known`, `missing` (three
  sentences of reasoning, generated before the decision), `changes_mac`, `action` (respond, tools, worker) and
  `goal`. The code follows the action. Its one constraint is not a wording rule but an invariant: a reading that
  sees a change request is a worker vote, because neither a direct answer nor a read-only lookup can make a change
  (`ThinkerVerdict.effectiveAction`). Doubted answers, unchecked assistant claims, session questions and the like
  are instructions to the model, not code paths.
- **Think in passes.** The decision is greedy (temperature 0). Each pass reasons, decides and ends with
  `think_more`: whether it is unsure and another look would change the action. When it is set, the next pass
  sees the whole prompt plus every earlier pass's thinking (needs, known, missing, action, goal) and is told to
  check and correct it. At most three extra passes (four in all). The last pass decides. An extra pass runs only
  while two generations stay free for what follows (the calls or worker and the reply). A pass that cannot be used
  ends the thinking, and the last usable one stands. With no budget for even one pass, the chat answers directly.
  An earlier design sampled two parallel readings and took a majority. It cost two generations on every turn,
  including greetings, and the readings could not build on each other.
- **Tools path in one generation.** For `tools`, the thinker writes the calls over all eight read-only lookup
  tools (`think.calls`) and vets them. No selector, no review.
- **Selector in one generation.** The `ToolsSelector` runs one pick (`tools.select`) that lists every tool the
  task may use, by group with the group's purpose, and returns names. `ToolGroup` keeps its groups for that
  listing and one vocabulary set that the worker's orientation search skips.
- **The worker's model decides to split.** The `split` step action is offered whenever the tree and budget allow
  it (never to a sub-worker); the prompt tells the model not to split one lookup or work on a single file. The
  up-front `worker.split` generation, `looksMultiPart`, `requireMatches`/`notApplicable` and the listing-word rule
  are gone. The orientation listing reaches the report only when nothing else was found.
- **`--agent`** still forces a worker, but after the decision: the goal and change intent are the model's.

## Consequences
- Cost: every chat turn pays one decision generation, plus one per extra pass the model asks for. Plain
  conversation paid none before and everything else paid one. A tools turn is now three generations (pass, calls,
  reply) when the first pass is sure, instead of four to seven (decision, one pick per group, reviews, calls, reply). A worker pays one selection generation
  instead of one per plausible group.
- The thinker's tests script the model's readings (`ThinkAgainTests`); nothing asserts wording any more.
- Remaining word lists, both outside the thinker and worker: `EnvironmentContext.asksAboutComputer` (whether to
  spend the computer-info lookup) and `Grounding.knownFolder` / `SearchTerms` (which folder to list and which
  names to pre-search). Both gather context; neither routes.
- `agent-architecture.html` is redrawn for this design: the actors, one turn end to end, the thinker's passes and the worker's rounds.
- To validate on the Mac: how often the model asks for another pass, and whether a later pass changes the action, and whether one pick over 15 to 21 tool names
  selects as well as the per-group picks did.
