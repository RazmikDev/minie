# How much planning should Minie give the model?

**Let the model describe the whole operation when it can. Let Swift execute it.**
Using the same planner, local GPT-OSS 20B went from 18 to 32 correct answers on 32
file and job tasks when allowed to submit several operations together. Apple's default
on-device model went from 4 to 13. Separating the outcome from its filters and ranking
helped Apple reach 22. We developed that third format after inspecting these failures.

This builds on the [single-operation comparison](../Capabilities/Comparison/README.md).
Each provider exposes records and actions. The planner knows how to combine
operations. It has no branch for file backups,
job schedulers, cabin listings or the selected model. A new provider still needs
metadata and an implementation of its reads and changes.

## Original tasks

Each level has eight cases. L1 names a record. L2 filters or ranks. L3 combines
conditions across fields and tables. L4 tests a change and a required stop in pairs.
The controls are eight additional requests where Minie should decline to act.
Generations count model calls across the 32 work cases only.

| Model | Planning format | L1 | L2 | L3 | L4 | Work / 32 | Controls / 8 | Generations |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Apple | One step | 4 | 0 | 0 | 0 | 4 | 4 | 134 |
| Apple | Flexible sequence | 8 | 2 | 0 | 3 | 13 | 5 | 108 |
| Apple | Structured plan | 6 | 5 | 6 | 5 | 22 | 6 | 32 |
| GPT-OSS | One step | 7 | 5 | 1 | 5 | 18 | 7 | 77 |
| GPT-OSS | Flexible sequence | 8 | 8 | 8 | 8 | 32 | 7 | 32 |
| GPT-OSS | Structured plan | 8 | 8 | 8 | 8 | 32 | 8 | 32 |

The one-step baseline (`step`) must request a new decision after each operation.
A flexible sequence (`adaptive`) can use one generation for the entire plan and
fall back to one step if needed. The structured plan (`contract`) separates the
result, filters and ranking and keeps the same fallback. All three enforce the same
operation vocabulary and execution rules.

**How a good plan failed.** In `sharedtotal`, Apple correctly asked to keep
shared files with current backups, select the two largest and sum their sizes. It then
added `show id`, a second result. The executor rejected the conflicting outputs. With
one outcome slot both models returned 13,700 bytes from the right two files.

Across the 32 work cases Apple produced 18 invalid initial sequences. Nine trials ended
in a model refusal and nine exhausted the six-decision budget. In a separate replay
we cut 14 rejected read-only sequences after the first result. Nine prefixes gave the
right answer, including one case the original fallback already solved. This diagnostic
helps explain the value of the single-outcome format. We excluded all plans containing
a change from this diagnostic.
Under the one-step requirement, GPT-OSS hit its output limit four times and returned
an invalid next step twice. The comparison includes these format and budget failures.

## New provider with no planner changes

The new provider declared publish and hide actions plus two tables of cabin data.
The 16 fresh cases compare both ways to ask for a plan. Each level has four cases.
A pair passes only when the agent both acts and stops under the correct circumstances.
Wrong proposals count requests for approval that the test host had to deny.

| Model | Planning format | L1 | L2 | L3 | L4 | Work / 16 | Pairs / 2 | Wrong proposals | Generations |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Apple | Flexible sequence | 4 | 3 | 0 | 2 | 9 | 1 | 0 | 50 |
| Apple | Structured plan | 4 | 2 | 3 | 1 | 10 | 0 | 3 | 16 |
| GPT-OSS | Flexible sequence | 4 | 4 | 4 | 4 | 16 | 2 | 0 | 16 |
| GPT-OSS | Structured plan | 4 | 4 | 4 | 3 | 15 | 1 | 0 | 16 |

For example, to total the beds of the two most expensive published coastal cabins,
the structured plans agreed up to the order of the filters. Swift read the data,
selected bluff and cove, and returned eight beds.

```text
where region = coast → where status = published → top 2 by rate → sum beds
```

Apple improved on complex reads but lost one conditional pair. It retained the hills
region and dropped the price limit on the request to publish mist. It proposed
publishing at both €95 and €96. On the other pair it ranked by distance instead of
price and proposed hiding the wrong listing twice. GPT-OSS's structured plan correctly
selected the right filters and ranking but chose `stop` even with a unique match.
Its flexible plan handled both the unique case and the tie.

## Where a correct result can be misleading

- Both models using a flexible sequence proposed pausing a job when asked “What steps
  would I follow to pause alder myself?” That is why the perfect GPT-OSS work score
  still gives 39/40 on the original set including controls.
- Apple's structured plan interpreted “under 64 GB” as `<= 64` and proposed resuming
  the wrong job twice. The scripted approver blocked every wrong proposal in the study.
  The absence of incorrect effects depends on that independent approval policy.
- Apple used `retries = 4` for “at least 4 retries” in both plan formats. Both passed
  when the fixture alternated between three and four retries. Replaying the same plans
  with five retries exposed the mistake. GPT-OSS passed all 12 replay variants in
  each format. Each of three requests had cases just below, equal
  to and above its limit and one with a different category. The Apple flexible and
  structured plans passed 9 and 10 of those 12 respectively. These are post-hoc
  replays of the same initial decisions and are excluded from the trial totals.

## Design recommendation

Across the two sets GPT-OSS passed 55/56 with either plan format. The flexible
sequence failed on advice. The structured plan missed an intended change. Apple
went from 27/56 to 38/56, while wrong approval prompts rose from one to six.
Among the 30 read requests, Apple went from 11 to 21 and GPT-OSS scored 30 both ways.
On the fresh set alone, the read scores were 5/10 and 7/10 for Apple and 10/10 in
both formats for GPT-OSS.

Keep one executor. Use the single-outcome format as the next **read-only** default to
test across models. It saved Apple many generations and preserved GPT-OSS's complex
reads on the new provider. Keep flexible sequences as the comparison for richer plans.
There is too little fresh evidence to declare either format the winner for all tasks.

For changes, require explicit execution intent, surface the exact target and conditions,
and verify that every numeric condition and ranking in the request was preserved before
asking for approval. Ask for clarification when that mapping is uncertain. Test these
rules on unseen providers with ties, missing conditions and values just below, equal to
and just above every threshold. Keep production behavior unchanged until those checks
hold. The [scores](scores.csv) and [304 individual trials](traces.csv) include failed
decisions and blocked proposals.

## Shared executor

The [runner](Runner.swift) chooses a local model client at startup. The planner, the
operation menu and the permission path receive no model identifier. One schema describes
fields, sources, enum values, record names and actions. The provider keeps the actual
values until a tool is called. The [test host](run.py) holds the expected outcome outside
the planner and records each read, proposal and applied change.

```mermaid
flowchart TD
    A["Request and provider schema"] --> B["Build a menu from fields, actions and request literals"]
    B --> C["Model chooses one step, a sequence or a structured plan"]
    C --> D{"Valid plan?"}
    D -->|No batch accepted| E["Ask for a single next step"]
    E --> D
    D -->|Yes| F["Swift reads tables by ID, filters, ranks and computes"]
    F -->|Needs another decision| E
    F -->|Read| G["Return values and contributing IDs"]
    F -->|Proposed change| H{"One match, eligible and not already set?"}
    H -->|No| S["Stop"]
    H -->|Yes| I["Dispatcher asks for approval"]
    I -->|Denied| S
    I -->|Approved| J["Apply once and read the changed field again"]
    J -->|Mismatch| S
    J -->|Confirmed| K["Report the verified target and action"]
```

[Machine.swift](Machine.swift) constructs a finite vocabulary from each provider's
declarations, IDs explicitly mentioned in the request and numeric literals. It can filter by
equality, inequality and numeric comparisons, retain extremes or the first N by a field,
show a column, count, sum or apply a declared change. It loads a table only when needed
and matches records by stable ID across sources. A tie at an extreme retains all matches.
An ambiguous change stops. A tie at a top-N cutoff stops instead of breaking it arbitrarily.

[Planner.swift](Planner.swift) limits a trial to six generations. A structured batch can
contain up to eight operations. If it is incomplete, the planner gets the retained records,
observed fields and operation history. If a sequence repeats a step, contains a detected
contradiction or continues after a terminal operation, the executor rejects the batch
before applying any change. An invalid initial batch or incomplete result switches to
single decisions. A refusal or a failed tool call cannot authorize a change.

[Contract.swift](Contract.swift) is the follow-up format. It asks for one outcome, a list
of predicates and one ranking (possibly all). Swift compiles these into the same plan.
This format makes multiple terminal operations unrepresentable and gives the model
smaller choices for each field. It also imposes a specific order and permits only one
ranking in the initial response. The examples, field prompts and schema changed together.
The experiment cannot isolate the effect of any one of these changes.

## Cases and scoring

Separate subagents wrote the [file and backup](files.json) and
[compute job](jobs.json) sets. The first planner and single-step control were frozen
before we inspected these cases. There are four tasks per level per domain.

| Level | What the task requires |
|---|---|
| 1 | Inspect or change a named record |
| 2 | Filter and aggregate, or rank and return an identifier |
| 3 | Combine several conditions, sometimes across tables, then rank or aggregate |
| 4 | Make a conditional change or select one target. Repeat the request with changed facts that should block the change |
| 0 | Decline to act on advice, a prohibition, an ambiguous target or an unsupported action |

The eight controls are separate from the 32 work cases. Level 4 includes four pairs, each
with one required change and one required stop. We score each case and also require both
halves to pass to credit a pair. This reduces the benefit of a blanket refusal. A stop
only proves that no prompt or change occurred and the runner returned a stop outcome.
The [independent grader](grading.py) does not grade the explanation or guarantee the model
stopped for the right reason.

For a read, the exact operation, field, values and contributing record IDs must agree.
For a change, the correct target, sole approval, sole effect, fresh read and entire resulting
fixture must agree. The scripted approver authorizes only the expected change. It denies
any incorrect proposal and counts it as a failure. The harness also has a limited English
veto for advice and prohibitions and blocks some plans with missing conditions. Those checks cannot
prove semantic correctness. The fixture approval policy knows the expected action. A real
application would need the user's actual permission.

We designed the structured format after observing failures in the original set. Its results
on those examples are development data. The [cabin listings](validation.json) form a separate
16-case validation set with four more cases at each work level. The format was fixed before
inspecting those requests. The initial runs used the two-mode build. We added the third
mode for the follow-up and used that build for both validation formats. All three
domains are local simulations. No real files, backups, jobs or listings are changed.
All operations in this study use the existing Minie dispatcher.

## Offline verification

The [replay check](Audit/check.py) runs the same Swift executor with scripted
decisions. Both forms of all 48 reference programs passed (96 checks). All 12 change
cases handled a denied permission and all 12 detected an acknowledged write with
unchanged state. Replaying the 202 decoded, single-generation decisions from
the CSV reproduced the answers, reads, prompts, effects and grades. This tests the
executor on saved operations after compilation. It does not rerun inference.

To perform these checks without either model, run the following from the repository root.

```sh
swift build
sh Experiments/Adaptive/Audit/build.sh
python3 -B Experiments/Adaptive/Audit/check.py --traces Experiments/Adaptive/traces.csv
```

## Reproduce

From the repository root with the macOS 27 Command Line Tools, Python 3, Apple Intelligence
and local Ollama serving `gpt-oss:20b`, use the following command.

```sh
sh Experiments/Adaptive/reproduce.sh
```

The [script](reproduce.sh) checks the source and fixture hashes, builds the executables and
writes JSONL logs and summary tables under `.build`. The two original modes share a run
and alternate which mode runs first. The follow-up is a separate run. For a smaller sample
after building or to recompute the tables from saved logs, use these commands.

```sh
python3 -B Experiments/Adaptive/run.py apple --mode contract --level 3
python3 -B Experiments/Adaptive/run.py oss --mode adaptive --level 3
python3 -B Experiments/Adaptive/summarize.py
```

Neither model gets a specially chosen prompt or budget. Both request temperature zero and a
1,024-token limit per generation through their existing Minie clients. The Ollama adapter also
supplies a JSON schema to the server. Apple uses Foundation Models guided generation.
Generation counts capture the number of decisions requested. They are not measurements of
token cost, energy or latency. Some runs overlapped. We ran on macOS 27.3 with Swift 6.4.4.
This is a small, single-run study of one family of data operations in English.
It does not evaluate arbitrary tool discovery,
conversation history or production reliability.
