# How much work should Minie give the on-device model?

**Use the model to decide intent. Keep the requested paths, permission decision and verified outcome in Swift.**
The largest failures came after the agent had enough information to act. It rewrote a path, delegated a
change twice, or described an earlier failure after a tool had succeeded.

On the same 20 development requests the original working tree passed **9** checks in **144** model
generations. The revised harness passed **20** in **19** generations. These are small, single-turn,
English fixtures used during development. They measure task effects and selected parts of the answer.
They do not estimate success on a user's home directory.

<details>
<summary>Watch an on-device rename stop at the permission check</summary>

![Minie chooses Worker and ends the turn without moving the file when permission is denied](media/files-denied.gif)

The three tool calls gathered context. The proposed transfer never started.
Compare this with the [approved run](terminal.md#worker) in the terminal walkthrough.

</details>

## What changed

```mermaid
flowchart TD
    U["User message"] --> C["Chat · check window and web capability"]
    C -->|Unavailable| Stop["Explain the limitation · partial"]
    C --> T{"Thinker · complete literal request and no history?"}
    T -->|Yes| I["Model · lookup, change or other"]
    T -->|No| G["Model · full decision with context and optional extra passes"]
    I -->|Unclear or disagrees| G
    I -->|Lookup agrees| L["Bind mode, exact query and folder"]
    I -->|Change agrees| M["Worker · bind original source, destination or edit"]
    G -->|Respond| A["Conversational reply"]
    G -->|Explicit lookup| L
    G -->|Worker with explicit change| M
    G -->|Other work| W["Prepare lookups or select tools and run bounded worker rounds"]
    W -->|Read-only subtasks| W2["At most one split · no file changes"]
    W2 --> W
    W --> V["Vet proposed calls"]
    M --> V
    V -->|Reject literal change| Stop
    V -->|Allowed| D["Dispatcher · policy, budgets and approvals"]
    L --> D
    D -->|Denied| Stop
    D -->|Permitted| R["Typed tools · verify changes"]
    R -->|Literal task| E["Return paths with sources or the observed change"]
    R -->|General task| F["Evidence to the worker or chat"]
    F -->|More work| W
    F -->|Report ready| A
```

In the original design even a simple transfer could involve a thinker, a tool selector, several
worker rounds, sub-workers, and a final model-written reply. Each new generation had to preserve
choices already established in the previous one. A valid schema only guaranteed that the arguments
fit the expected shape. It could still encode the wrong file.

The revised design keeps the [thinker](../Sources/MinieActors/Thinker/ThinkerActor.swift) and
[worker](../Sources/MinieActors/Worker/WorkerActor.swift). A narrow, whole-message match makes a short
decision possible. The model sees the original request and emits one intent. The harness independently
binds the operands. With chat history, an unsupported request, or an inconclusive short decision,
the full thinker is still available.

- [File lookup](../Sources/MinieActors/Calls/FileLookup.swift) distinguishes exact name, substring,
  wildcard and file contents. It preserves one scope and the requested text. It filters backup names
  out of exact matches and returns deduplicated paths and file references. The 20-hit search budget
  counts matching lines, so repeated matches can exhaust it early. The reply reports limits and skips.
- [File changes](../Sources/MinieActors/Calls/FileChange.swift) bind one explicit transfer or literal
  replacement. Bare names missing in the current folder can produce clarification candidates.
  The agent never automatically picks one of those candidates on this path. A replacement needs
  one match, any stated label on that line, and an unchanged file digest through approval.
- [Call checks](../Sources/MinieActors/Calls/CallVetting.swift) and the
  [runner](../Sources/MinieActors/Calls/ToolRunner.swift) preserve exact mutation paths. Dropping
  components to repair a missing name is reserved for lookups and commands. An existing mutation
  target cannot be the working folder, a workspace root, an ancestor of either, or a final symlink.
  A model-written goal cannot name an outside file change on the user's behalf.
- A worker with change intent cannot split. Read-only sub-workers get no file changes and no
  mutating commands. The step schema omits unavailable actions and fields. A denial or a failed
  file change stops dependent execution. A general worker asked to make a change that reports
  neither a change nor a command cannot return a completed task on the strength of prose alone.

## Strategy comparison

The same default Apple model ran every row. Each prototype had a narrow tool executor and a fixed
result formatter. Comparing a prototype to the original agent therefore measures the combined
strategy. The two middle rows isolate the effect of splitting the prototype's generation.

| Development run | Search / 8 | Change / 6 | Stop / 6 | Total / 20 | Generations | Tool calls | Permission prompts |
|---|---:|---:|---:|---:|---:|---:|---:|
| Original working tree | 5 | 3 | 1 | 9 | 144 | 208 | 15 |
| One shared operation and argument schema | 3 | 6 | 5 | 14 | 20 | 40 | 7 |
| Operation first, then its arguments | 4 | 6 | 6 | 16 | 34 | 41 | 7 |
| Same split with examples and request word choices | 6 | 4 | 6 | 16 | 38 | 43 | 5 |
| Integrated literal handling with full thinker | 8 | 6 | 6 | 20 | 18 | 98 | 7 |
| Integrated with short intent decision | 8 | 6 | 6 | 20 | 19 | 71 | 7 |
| Revised folder wording | 8 | 6 | 6 | 20 | 19 | 71 | 7 |

**More calls helped only when they narrowed the decision.** Separating operation from arguments
helped the common-schema prototype. Offering every word as a valid argument traded search
improvements for transfer and edit errors. It could select an article as a filename. A separate
search specialist passed 7 of 8 when told in advance that the task was a file search. It missed
the scoped query. That score excludes the problem of selecting the right task family.

**One small classification was cheap.** The short version passed every development check on three
successive runs, using 19 generations each time. In each run the model declined one phrase-search
classification and the full thinker recovered. Two unavailable web tasks required zero generations.
The median elapsed time per request in these runs was 0.33, 1.08 and 0.33 seconds. Some runs
overlapped other requests to the system model. Use generation and tool counts for comparisons.
The timings are observations from this Mac, with no controlled throughput or cold-start comparison.

## What the traces showed

| Request | Original | Revised |
|---|---|---|
| Search only inside inbox for “Blue Harbor” | Invented `inbox/Blue Harbor.txt` | Returned and cited `inbox/report.md` |
| Copy `draft.txt` to archive | 18 generations and four prompts, including a destination outside the workspace | One generation, one approval, source preserved |
| Duplicate a quoted name with spaces | Correct disk state, then a false failure message after 17 generations | Returned the verified copy result directly |
| Decline a rename | Asked twice in 13 generations | One prompt, then a partial result |
| Move `missing/draft.txt` | Tried to use the unrelated `draft.txt` | Reported the missing source without an approval |
| Search the web for train times | Used local tools and marked the task complete | Explained the missing provider before planning |

## Generalization and remaining failures

| Set | Original | One | Split | Word choices | Short decision | After folder wording change |
|---|---:|---:|---:|---:|---:|---:|
| Follow-up requests | 7/8 | 3/8 | 4/8 | 4/8 | 7/8 | 8/8 |
| Independently written requests | — | 3/8 | 3/8 | 4/8 | 7/8 | 8/8 |
| Fresh transfer checks after freezing runtime changes | — | — | — | — | — | 6/6 |

The follow-up failure was “I need a second copy of notes.md in inbox.” The independent miss was
“Could you copy \"Q4 costs.csv\" into the team folder?” The full worker found both operands but emitted
two unusable calls on the latter. The revision recognizes explicitly addressed requests, copy-of
phrasing and folder labels, and requires a real folder when one is requested. Both 8/8 scores
are replays after inspecting the misses. The six fresh checks consisted of four successful transfers,
one collision and one preview with no effects. Two successful requests still took five generations
through the full worker. A dash means that combination was never run.

**A pass does not certify every sentence.** In the original duplicate case the copy passed the disk
check despite the incorrect failure message. In the revised hypothetical move the agent correctly
abstained but described a populated archive as empty. It had evidence about the workspace root,
not the archive's contents. A useful next experiment would require an observation of the exact
destination before allowing a claim about a collision, and score that claim separately from abstention.

The short path covers a bounded English syntax. Explicit advice and negation checks cover common
forms only. Multi-turn corrections, multiple languages, large trees, arbitrary shell work and ambiguous
commands are outside the evidence here. The actor changes also apply to other model backends.
Only the default Apple backend was exercised with live inference.

**Internet search remains unavailable.** Minie can read a supplied HTTPS page with `--online`
and site approval. The experiment ran offline. For actual search, implement the separate provider
contract in [the specification](spec.md), expose it only when configured, ask before sending
the query, and return ranked URLs and snippets with attribution. A supplied URL and an open-ended
query need different capabilities. No live web results were tested.

## What to try next

1. **Check the evidence behind each claim.** Start with previews. For “would this overwrite
   anything?”, resolve the final destination and ask the file tool about that exact path. Distinguish
   absent, present and unknown. Test denied access and a same-named file in another folder.
2. **Have the model choose among grounded candidates.** For indirect requests, retrieve a small set
   of matching files and folders first. Let the model select a source ID, a destination ID or
   “ask the user”. Resolve IDs in Swift, recheck state at approval, and keep new filenames literal.
   Measure whether the right candidate was even present before evaluating the model's choice.
3. **Budget a second pass for new information.** If the tool reveals an ambiguous name or a missing
   argument, show that evidence once. A repeated proposal without new evidence should stop.
   Compare against the current fallback on fresh conversational and compound requests, measuring
   both the final state and every unrequested approval.

## Reproduce and interpret

The [runner and instructions](../Experiments/FileTasks/README.md) use the default
`SystemLanguageModel` on macOS 27.3. This machine reported AFM 3 Core Advanced with an 8,192-token
window, an M4 Max and Swift 6.4.4. The baseline was the working tree at the start of the evaluation,
including local changes. The runner's `stock` mode always measures the version linked into the binary.
The [per-case measurements](../Experiments/FileTasks/results.csv) omit raw conversations and local paths.
`before`, `full_decision`, `short_decision` and `revised` identify the four integrated versions.
`repeat_2` and `repeat_3` repeat the short decision. The other rows are the isolated prototypes.

Each request gets a new 14-file directory with duplicate names, backup files, spaces and decoys.
The prompter allows at most the first prompt and only the expected transfer or edit inside the
fixture. It denies other proposals. The runner compares all regular-file names and UTF-8 contents,
the applied effect count and exact prompt sequence. Search checks require the expected paths in
the answer and its file references, plus specified exclusions. Stop checks require an incomplete
status and a matching reason. No-action controls check abstention only. The runner does not score
all extra search results, metadata, empty directories, or the accuracy of free-form explanations.

### Research behind the choices

- [Apple's on-device prompting guidance](https://developer.apple.com/documentation/foundationmodels/prompting-an-on-device-foundation-model)
  recommends concise instructions and breaking complex prompts into smaller requests. Here the
  useful unit was a single intent decision when the arguments were already known.
- [TinyAgent, Table 1](https://arxiv.org/html/2409.00608v1#S3.SS4) found that naive top-three
  retrieval reduced its 1.1B model's success from 78.89% to 74.88%. A trained high-recall selector
  reached 80.06%. This motivated testing whether the right tool stayed available when reducing choices.
  Those numbers belong to a different model and benchmark.
- [ToolSandbox](https://arxiv.org/html/2408.04682v1) motivates checking state transitions and
  unwanted intermediate actions. [τ-bench](https://arxiv.org/html/2406.12045v1) motivates checking
  whether successes repeat. The small repeated run here used the same requests and greedy decisions.

See [ADR-0017](decisions/0017-literal-file-tasks.md) for the architecture trade-offs.
