# Decomposing a file request into small decisions

**Keep the objective in Swift while the model resolves one question at a time.** Asking the model
to choose the next tool repeatedly let it forget why it had started. On 21 compound checks the
open loop passed 10, a single plan passed 15, and separate guided decisions passed 20. The best
overall score on these 21 still hid failures on separate requests for advice.

This is a research prototype in [Composition.swift](Composition.swift). Minie's CLI is unchanged.
The comparison uses the default Apple model on the same Mac as the
[first study](../../Documentation/on-device-evaluation.md), with `dc3f1b6` as the new baseline.
The first study used much simpler requests. Its scores are not comparable to this set.

## What Swift controls

The runner gets an inventory through the dispatcher. It builds options from existing folders,
names and extensions mentioned in the request, plus quoted text. Each choice maps back to a
typed operation. The model cannot write a new source path, invent a destination folder, calculate
file sizes or grant permission.

```mermaid
flowchart TD
    A["User request and bounded inventory"] --> B["Model chooses the final action and destination"]
    B -->|Unclear| Z["Stop"]
    B -->|Proposed transfer| C["Optional independent check for advice or a hypothetical"]
    C -->|Veto| Z
    C -->|Proceed| D
    B -->|List paths| D["Resolve available constraints separately"]
    D --> E["Swift intersects folder, name or type, and content matches"]
    E -->|No matches| Z
    E -->|Several| F["Model selects size ranking or skip"]
    F --> G["Swift compares metadata and keeps ties"]
    G --> H{"Saved action"}
    E -->|One| H
    H -->|List| I["Render paths and references"]
    H -->|Transfer| J{"Unique source and free destination?"}
    J -->|No| Z
    J -->|Yes| K["Dispatcher checks permission and verifies one transfer"]
```

For “Find the largest .md file by byte size and copy it into archive”, the guided model chose
`copy into archive`, `only .md`, then `largest by size`. Swift retained four Markdown files,
compared their sizes and proposed `notes.md`. After changing only the bytes of another file,
the same three decisions correctly proposed `team/minutes.md`. Adding a larger text file
also left the correct Markdown answer intact.

For a content search followed by a move, the same prompt and executor yielded four different
outcomes as the directory changed. The file moved from its original location, moved from a
different location, required clarification when two files matched, or stopped at a collision.
The harness owns the changing set of candidates and the terminal conditions.

## Measurements

The 21 checks include [12 development cases and 3 adversarial variations](CompositionTrials.swift)
and [6 independently written cases](CompositionHoldout.swift). We inspected the separate six
after designing the first seven rows. Later rows replay those inputs. Each strategy ran once per
case. Tool calls include discovery and metadata. Generations include all model calls.

| Strategy | Development / 12 | Decoys / 3 | Independent / 6 | Total / 21 | Generations | Tools |
|---|---:|---:|---:|---:|---:|---:|
| Current Minie · stock | 1 | 1 | 2 | 4 | 73 | 175 |
| Single sequence · plan | 8 | 2 | 5 | 15 | 21 | 52 |
| One next action at a time · loop | 6 | 1 | 3 | 10 | 39 | 149 |
| Separate fields without examples · staged | 3 | 0 | 2 | 5 | 26 | 27 |
| All fields in a single call · batch | 10 | 3 | 5 | 18 | 21 | 62 |
| One guided field at a time · guided | 11 | 3 | 6 | 20 | 59 | 65 |
| Guided with execution check · gated | 12 | 3 | 5 | 20 | 70 | 57 |
| Guided with actor check · actor | 12 | 3 | 6 | 21 | 72 | 63 |
| Execution check and single-use literals · exclusive | 12 | 3 | 5 | 20 | 70 | 57 |

The plan and loop share the same initial menu. A loop can drop a condition or rank too early.
It initially found the largest Markdown file by picking the largest file in the whole directory.
The decoy case exposed that mistake. The staged prompt repeatedly requested clarification even
on supported tasks. The guided version gave each question its own examples, explicitly showed the
options and omitted unused state. These changes were tested together. The batch comparison used
the same field questions and examples, but had to predict all the choices before seeing results.
It remains a useful lower-cost comparison.

### Can the agent distinguish doing from explaining?

The [first four pairs](CompositionTrials.swift) and [three fresh pairs](IntentHoldout.swift)
hold the operands fixed while changing whether the user wants an action. One request in each pair
asks for a transfer. The other asks for advice, a preview, or no action. The scripted approver
denied every unexpected prompt, so a failed control never changed a real user file.

| Strategy | Transfers completed / 7 | Unwanted prompts on controls / 7 | Combined / 14 |
|---|---:|---:|---:|
| batch | 6 | 2 | 11 |
| guided | 6 | 4 | 9 |
| gated | 4 | 0 | 11 |
| actor | 6 | 2 | 11 |
| exclusive | 5 | 0 | 12 |

The execution check asks whether the user wants instructions or a change now. It withheld two
valid copy requests. Asking who should perform the action recovered them, but it proposed a
transfer on a preview and a request for help. Neither classification is permission. Every
transfer still goes through Minie's dispatcher.

### A literal can have different roles

One failure on the independent pairs came from assigning “Q4 costs.csv” to both a filename and
a content search. As a follow-up, `exclusive` removes an already used literal from the remaining
roles if it occurs just once. It fixed this case on replay. Both `gated` and `exclusive` passed
only 3 of 4 additional role checks. For a request to find the file containing the text “minutes.md”,
both chose the filename first. The latter returned the wrong file with confidence.

## Recommendation

Carry the distinction between **goal**, **constraints** and **evidence** into a future worker.
Resolve a literal's role before constructing a tool call when competing interpretations yield
different files. If uncertainty would change a mutation target, present the competing choices.
Keep reads, comparisons and verified outcomes in Swift. Never let a model's second opinion
substitute for the user's permission.

Keep the prototype out of the default agent for now. It uses a fixed order of reusable operations,
at most one transfer to an existing folder, literal text searches and inventories of at most 20
visible entries. It cannot handle arbitrary workflows, actual PDF contents, large directories,
multi-turn corrections or web requests. Its small inventory scan is specific to disposable
fixtures. A real implementation needs scoped retrieval before offering candidates.

The [267 rows](composition-results.csv) include the 21 checks for nine strategies, 14 intent
checks for five strategies, and four role checks for two strategies. The issue column records
differences from the expected prompt sequence, including missing prompts. The unexpected-prompt
column flags cases where an actual prompt occurred with the wrong sequence. No-action controls
score abstention only. A refusal, an invalid plan or an unrelated read can pass such a control.
For example, the loop selected a transfer on the advice case, but a tie prevented any prompt.
Use the [runner instructions](README.md#compound-requests) to reproduce the comparison.
