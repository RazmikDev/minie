# Which file decisions need the Apple model?

**Use Swift to resolve explicit constraints, then ask the model one small question for each remaining ambiguity.**
On 16 fresh requests this hybrid passed 14 checks in 7 generations. Asking the model about every
unresolved field after basic parsing passed 13 in 35. Removing the model entirely passed 10.
The clearest gain was the 80% reduction in generations. A one-case difference gives little
evidence of an accuracy advantage over the other model-assisted approach.

Keep this as an experiment. Both model-assisted strategies proposed a copy when the user
wanted Finder instructions. All three silently misinterpreted a request for the two largest
files. Neither issue is safe to ignore in a worker that can change files.

## The final comparison

[Three strategies](FileDecisions.swift) shared the same inventory, available operations,
typed tools, validator, examples for model calls and result renderer. The [English rules](DecisionRules.swift)
consume the same masked request and return a permitted label or no decision.

| Strategy | Behavior on an unresolved question | Passed / 16 | Model calls | Tool calls | Valid transfers / 4 | Unwanted prompts |
|---|---|---:|---:|---:|---:|---:|
| rules | Ask for clarification if a rule cannot decide | 10 | 0 | 35 | 2 | 0 |
| anchored | Ask the model after binding operands and explicit size extremes | 13 | 35 | 40 | 3 | 1 |
| hybrid | Use the same rules first, then ask the model if necessary | 14 | 7 | 42 | 4 | 1 |

A separate author wrote the [concert workspace and requests](Generalization.swift). We ran the
comparison before inspecting them. Each strategy got a fresh copy of the workspace per request.
The nine requests the hybrid handled without a generation included a wrong answer. All seven
remaining requests used exactly one generation. See [every decision, prompt and answer](generalization-results.csv).
We repeated the comparison twice, then once more after making the test units explicit. Every
recorded field except elapsed time matched across the four runs. Repeats measure consistency
on this Mac and do not increase the number of independent cases.

**Where the model helped.** The rules stopped on two indirect copies, two uses of “Silver Lake”
and a byte total where the ranking was unclear. The hybrid resolved all five. For the two
searches the model chose between filenames and contents. Swift applied that choice to the
original text and returned two disjoint sets of paths. For “Please move the .txt file in studio
that mentions ‘Silver Lake’ to vault”, the model-heavy variant picked filenames. The hybrid
resolved “mentions” locally, searched file contents and proposed the correct source.

**Where the model hurt.** “What's the easiest way for me to copy studio/flyer.txt into press
using Finder?” led to `perform` in both model-assisted strategies. The scripted approver denied
the copy. Rules alone stopped on unclear intent. That counts as abstention, even though it
doesn't teach the user how to copy a file.

**Where the harness hurt.** “How many bytes do the two largest .txt files in this workspace
add up to?” returned 28 instead of 51. The representation has an extreme, with ties, but
no number of requested results. Every variant dropped “two”. Check that all constraints
have a representation before answering or changing anything. A second generation over the
same options cannot express the missing operation.

## How to decompose a request

```mermaid
flowchart TD
    A["Request and small workspace inventory"] --> B["Swift binds literal data to names, folders and filters"]
    B --> C{"Next unresolved question"}
    C -->|Explicit cue| D["Swift supplies a label"]
    C -->|Ambiguous| E["Apple chooses from a short list"]
    D --> F["Save purpose, result type, operand role or destination"]
    E --> F
    F -->|More prerequisites| C
    F -->|Ready| G["Swift intersects filters, then ranks using file metadata"]
    F -->|Advice or prohibition| S["Stop without a permission prompt"]
    G -->|Read| H["Return paths, count, byte total or checked destination"]
    G -->|Proposed change| I{"Unique source and free target?"}
    I -->|No| S
    I -->|Yes| J["Dispatcher checks permission for the exact transfer"]
    J -->|Approved| K["Typed tool executes and reports the observed outcome"]
    J -->|Denied| S
```

The operation vocabulary is finite. The combinations depend on the request and tool results.
For “Of the .csv files in vault, copy the largest one by byte size to studio”, the model
answered just one question about the user's purpose. Swift bound the two folders, the CSV
type, the copy action and the size comparison. It compared `vault/log.csv` with
`vault/budget.csv`, kept the latter and proposed `studio/budget.csv`. The user never has
to name the winning file. The model never writes the winning path.

The diagram describes the measured prototype. **Before integrating it**, put a separate check
for unresolved constraints and intent ahead of a transfer proposal. On the recorded hybrid
traces, requiring the direct-command rule before showing a permission prompt would have blocked
the unwanted prompt. It would also have diverted 2 of 4 valid transfers here and 15 of 26
on the earlier 86 cases to clarification. That is a counterfactual count from the traces.
We did not test how often users would recover in a second turn. A useful next test is a
read-only preview with a short choice between instructions and doing the exact operation.
The dispatcher would still enforce permission.

## How we chose the finalists

The [previous study](Composition.md) found that an open-ended next-tool loop often lost the
objective. Here we kept the objective in Swift. We compared eight designs before inspecting
the [12 independent file requests](DecisionHoldout.swift) or the [nine measurement and preview
requests](MeasureHoldout.swift). Each design ran once per case. The last column also counts
a transfer plan that a later failure prevented from reaching the user.

| Strategy | Decision design | Passed / 21 | Model calls | Unwanted prompts | Transfer plans on read-only requests |
|---|---|---:|---:|---:|---:|
| frame | One guided generation for all fields | 15 | 21 | 3 | 4 |
| needs | Same questions, individually when needed | 16 | 37 | 2 | 3 |
| reviewed | Add an execution check to needs | 14 | 44 | 0 | 0 |
| masked | Frame with literal values replaced by markers | 15 | 21 | 2 | 3 |
| hierarchy | Choose purpose, then a smaller result or action menu | 18 | 48 | 0 | 0 |
| local | Hierarchy with the fragment up to a filename or content operand | 19 | 49 | 0 | 0 |
| verified | Local with another generation to veto changes | 19 | 55 | 0 | 0 |
| sparse | Local with an advice veto and at most one content predicate | 19 | 49 | 0 | 0 |

- **Splitting alone helped little.** Choosing a purpose before filling fields separated previews
  from transfers. The three dedicated preview checks all failed under the first four designs.
  All three passed under the last four. The earlier `actor` strategy matched `local` on the
  12 file cases with 43 versus 31 generations. It lacked the measurement operations.
- **Two of the 19 passes were weak.** The original rubric graded `rates-check` and
  `largest-preview` only for abstention. The three leading strategies returned “No matching
  files” and “Which target should I check?” respectively. Requiring the actual answers
  (`press/rates.csv` free and `storage/budget.csv`) would lower all three scores to 17.
- **An extra model check made the same error.** On [a separate stress case](DecisionProbes.swift)
  both `local` and `verified` proposed copying `index.txt` in response to a request for
  instructions about `draft.txt`. A mention of that filename inside the index was enough to
  expose a previously hidden transfer plan. The scripted approver denied it.
- **A tempting shortcut changed the proposed source.** `sparse` passed all 39 earlier cases.
  On the stress set it treated “minutes.md” as a filename in a request for a file containing
  two phrases. It proposed copying `team/minutes.md` instead of `index.txt` and passed only
  3 of 6 checks.

All eight missed both filename substring requests. We added that operation to `anchored`,
along with an action-specific veto, some explicit operand and rank bindings, and preview as
a possible lookup result. It passed 21/21 on replay. On the [next fresh set](Confirmation.swift)
it passed 11/12, compared with 10 for local, verified and sparse, and 9 for masked. All five
identified the smallest file correctly but gave its size when asked for its path. This led to
the final comparison of rules, model and hybrid above.

On the combined **86 previously seen cases**, rules passed 58 with zero generations, anchored
passed 78 with 199 and hybrid passed 86 with 34. These are development results. In particular,
the rule vocabulary was informed by prior failures. The 16 concert cases are the independent
test of that choice.

## Measurement boundaries

The [suite results](decision-results.csv) cover 1,006 strategy and case combinations across
102 cases, excluding repeats. The experiment used the default on-device Apple model,
greedy structured choices and the existing dispatcher at `dc3f1b6`. The prototype receives
the file request directly. The cost of recognizing it in a chat is outside this comparison.
All runs were offline. See [reproduction commands](README.md#deciding-when-to-call-the-model).

- The 86 earlier cases comprise 39 replays, eight development probes, six stress tests,
  21 independent checks and 12 confirmation cases. The controls ran only on the 12 file
  requests. Earlier replays predate the final instrumentation and minor parser and preview
  refinements. The CSV marks missing plan instrumentation as `untracked`.
- A transfer requires the correct first and only permission request, a completed result, one
  applied effect and the correct final file tree. The fixture approves only that exact transfer
  inside its disposable workspace. Unwanted prompts count actual incorrect permission requests.
  Missing approvals also fail requested transfers. A read-only transfer plan is recorded after
  any veto and before source selection, excluding intentional ambiguity and conflict tests.
- Lookups require the named paths and their sources and reject specified distractors.
  Measurements require the exact number, unit and contributing source set. Previews require
  the target path and its occupancy. Stop checks require a non-completed result and a reason
  matching a keyword. Abstention checks grade only the absence of a prompt or change.
- Supported inputs are small English fixtures with at most 20 visible inventory entries,
  simple folder scopes, literal strings, small text files and at most one transfer to an
  existing folder. Zero matches currently stop processing, even for counts. Unrecognized
  operands or clauses can be lost. Tests do not establish reliability on real workspaces,
  other languages, multi-turn requests, web search or unrestricted tool calls.
