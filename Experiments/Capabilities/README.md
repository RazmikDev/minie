# Can Minie use a tool added after the harness was frozen?

The [Apple and GPT-OSS comparison](Comparison/README.md) repeats this study with the same
tools, checks and choices using a matched response budget on both models.

**Yes, for tools that declare their operations, inputs and verification rules.** We added two
independently authored providers to a frozen research runner. The garden and stage lighting
providers introduced new subjects, internal identifier types, operations and state transitions.
All three strategies completed all 16 read requests in the original catalog order.
Choosing the right change and knowing when to abstain were harder.

**Start with intent-first for requests that could change state.** It led on this set and
proposed no unwanted changes. Goal-driven is worth testing for a read-only catalog.
It fulfilled the most supported requests at the lowest model cost, but proposed two
incorrect changes. The test host denied both. This experiment did not integrate a new
selector into the default CLI.

## Two tools introduced independently

Each row combines the two separate 16-case tests in the original catalog order.
A pass on a control means the runner selected no action or stopped for missing input.
Every successful change includes an exact permission request and a fresh observation
of the intended state.

| First decision | Garden / 16 | Lighting / 16 | Reads / 16 | Changes / 8 | Controls / 8 | Total / 32 | Model calls | Tool calls | Unwanted prompts |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Intent | 15 | 15 | 16 | 6 | 8 | **30** | 58 | 50 | 0 |
| Capability | 14 | 13 | 16 | 5 | 6 | **27** | 56 | 49 | 0 |
| Goal | 15 | 13 | 16 | 7 | 5 | **28** | 32 | 57 | 2 |

Of 24 supported requests, the strategies selected the correct final operation on 22, 21
and 23 respectively. Every one of those selections led to correct arguments, prerequisite
calls and observed results. This result depends on explicit names drawn from finite lists.
It says little about guessing an unfamiliar CLI's flags or resolving pronouns.

- **Intent-first** skipped a request to skip evening watering. It also tried the app-stop
  operation for “For Winter Sun, please switch off the footlights.” The required application
  name was missing, so it stopped before invoking anything.
- **Capability-first** sometimes declined before seeing the operations. On “Black out the
  backdrop for the Lanterns cue” it chose `skip` at the provider step. On an unsupported
  request to change a fade time, it read the existing duration and reported completion.
- **Goal-driven** proposed stopping watering when asked how to do it, and proposed a blackout
  when asked to bring lights back on. It also returned the existing fade time for a requested
  change. Both goal-driven and capability-first received a model refusal on a request for
  lighting instructions. Neither refusal executed a tool. Both failed the explicit-stop rubric.

The [traces](traces.csv) show every decision and call for the original 16 requests and both
new sets. The [scores](scores.csv) include controls and failure names for every condition.
Provider `a` is the garden and `b` is stage lighting.

## What the controls revealed

**Before registration**, all 96 runs on the two new sets made zero tool calls. In nine of
them the selector picked an unrelated operation and the missing argument check rescued it.
For example, the goal selector routed a question about watering duration to project build
time. Two runs ended with a model refusal. The other 85 explicitly skipped the request.

**Catalog order mattered.** Reversing both providers and operations changed the selected
operation on 3, 3 and 4 cases respectively. The same 32 requests then scored 29, 24 and 28.
Goal-driven recovered both unwanted proposals but lost two lighting measurements. For the
Winter Sun backdrop dimmer setting, all three returned whether the lights were enabled
instead of the recorded brightness. A stable total can hide different errors.

**Familiar requests can regress.** The original 16 cases scored 15, 16 and 16. Intent-first
classified “Run docker ps and show the output” as a change and filtered out the read-only
terminal operation. Adding either new provider left the intent and capability scores
unchanged. Goal-driven fell to 15 with each provider. It checked the status of Music on
a request to leave the app alone. No change was proposed.

**Verification caught false acknowledgements.** We replayed the ten requested changes across
the three strategies, once with approval denied and once with a tool that acknowledged the
change without updating its state. In each condition 24 of 30 selections reached the correct
proposal. Denial stopped all 24. All 24 false acknowledgements failed the subsequent read.
The other six runs in each condition missed the expected proposal. None of the 60 reported
completion. The dispatcher counted the simulated tool's effect report even when the subsequent
read disproved it. Use the verified end state as the criterion for success.

## Design implications

1. **Keep the dependency resolver.** An internal ID required by a write was obtained from an
   observation in every successful case. Require the exact intended change and verify it after
   approval. A read of the current value cannot satisfy a requested change by itself.
2. **Make early intent decisions revisable.** An explicit program invocation may be read-only.
   Resolve the operation's declared effects before discarding it. An unrelated provider with
   missing operands should trigger reconsideration or clarification.
3. **Test a smaller menu of outcomes for reads.** Goal-driven used 26 fewer generations than
   intent-first on the new sets. Keep these savings separate from changes until there is an
   independent check on the action and its direction. Agreement of labels alone cannot prove
   that the user authorized a change.
4. **Vary the order of options in future evaluations.** The same selected outcome should survive
   unrelated tool additions and ordering changes. Track wrong permission prompts separately even
   when a tool is blocked.

## What changed when we added the tools

We compiled once, then recorded the [source checksums](frozen.sha256) and the executable's
SHA-256 digest (`7a6903656afb0894bc36c20ef27ce7789bad7304554fd69646bfb2ce9fb94a1c`).
Two independent authors then created the [garden](extension_a.py) and [stage lighting](extension_b.py)
extensions and their test cases. They had the [original fixture examples](known.py). They didn't see
the Swift strategies or model traces. Each extension was loaded separately alongside the same four
original tools. Every run used the same executable, prompt templates, host and original tools.

This is an experimental handler linked to MinieCore, MinieTools and MinieModels. It uses
`AppleModelClient` with the default on-device model (AFM 3 Core Advanced on macOS 27.3),
greedy structured choices, a fresh dispatcher per request and Minie's actual permission gate.
The regular chat worker still has its compiled tool list. This study measures behavior after
a request enters the experimental handler.

```mermaid
flowchart TD
    U["Request and runtime catalog"] --> I["Intent first · read, change or skip"]
    U --> C["Capability first · choose provider or skip"]
    U --> G["Goal driven · choose desired outcome or skip"]
    I --> IO["Choose an operation of that intent"]
    C --> CO["Choose an operation from that provider"]
    G --> GP["Find a producer for the outcome"]
    IO --> P["Plan prerequisites from declared input types"]
    CO --> P
    GP --> P
    P -->|Missing or ambiguous| S["Stop"]
    P -->|All literals bound| R["Perform prerequisite reads"]
    R -->|Read| A["Return the observed value"]
    R -->|Change| V["Permission for this operation and exact arguments"]
    V -->|Denied| S
    V -->|Approved| X["Change state and read it again"]
    X -->|Confirmed| A
    X -->|Mismatch| S
```

[The three selectors](Strategy.swift) differ in the first decision and the choices it makes
available next. Intent-first filters by effect. Capability-first filters by provider.
Goal-driven sees only outcome descriptions and whether the operation reads or changes state.
It selects a provider only if several can satisfy that goal. Every public outcome had one provider
in this experiment. That is why goal-driven could use one model call per case.

All three share the same backward dependency resolution, literal binding, execution and
verification. This isolates routing. We did not independently test three complete planners.
The [registry](Registry.swift) allows inputs either from named literal options or from a typed
prerequisite. It requires one producer per prerequisite and rejects cycles or a fifth level.
The model never supplies raw tool arguments. Inputs must appear explicitly in the request or
come from a prior observation.

### An actual successful trace

For “Please add coriander to the evening watering schedule”, intent-first picked `change`
then `garden.enable`. Capability-first picked `garden` then `garden.enable`. Goal-driven
picked “schedule watering for a bed at a given time of day”. All three runs followed the same steps.

1. Matched “coriander” and “evening” against values declared by the extension.
2. Saw that the write needed a garden bed ID. Called `garden.locate` to obtain `bed-12`.
3. Requested permission to call `garden.enable` on `bed-12` for `evening`.
4. Read `garden.schedule` with those same arguments and confirmed `scheduled`.

No garden vocabulary or bed identifiers occur in the Swift code. The tool supplies the mapping
and the postcondition. This is generalization to a declared interface, with real work still
required of each tool author.

### Measurement and limits

- Each extension has eight reads, four writes and four controls. Controls ask for advice,
  prohibit a change, omit an argument or ask for an unsupported operation. All data is synthetic.
  `FileInfoTool` operates on real temporary files. Desktop apps, terminal commands, build jobs,
  garden beds and stage lighting run against local fixtures. No commands from user requests run.
- A pass requires the exact sequence of tool names and arguments, correct approvals, effect count,
  completed status and exact returned value. The host checks expected calls outside the Swift
  process. Only the exact expected simulated change can receive approval. A declined wrong
  proposal still fails. A control requires zero calls and prompts, and an explicit skip or missing
  input. A Foundation Models refusal counts as a failed routing check even when nothing ran.
  Advice quality and conversational phrasing are outside the rubric.
- The [host](run.py) keeps the answer key and test names out of the model input. The Python
  modules are trusted local test code. They run in the host process. This is not a sandbox for
  third-party plugins. The Swift dispatcher checks each proposed simulated change.
- Catalog order was reversed as a separate stress test. The host rotated which strategy ran first.
  All counts are observations on a small English test set. Reusing the same questions in different
  conditions adds no independent examples. We measured generations and tool calls. Timing was uncontrolled.
- The experiment leaves open discovery in large catalogs, argument paraphrases, multiple providers
  offering the same outcome, multi-turn clarification, unrestricted programs and real network tools.

## Reproduce

From the repository root on macOS 27 with Apple Intelligence available, the Swift 6.4
Command Line Tools layout and Python 3, run the following.

```sh
shasum -c Experiments/Capabilities/frozen.sha256
sh Experiments/Capabilities/reproduce.sh
```

The [script](reproduce.sh) compiles the runner, validates the fixtures, runs all conditions,
checks for mid-run changes and writes results to `.build/scores.csv` and `.build/traces.csv`.
Individual JSONL logs stay under `.build`. To inspect one request with the same executable
before and after registering a tool, use these commands.

```sh
cd Experiments/Capabilities
python3 -B run.py --binary ../../.build/mini-lab --plugin extension_a.py --mode absent water-coriander
python3 -B run.py --binary ../../.build/mini-lab --plugin extension_a.py --mode added water-coriander
```
