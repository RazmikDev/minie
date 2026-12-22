# How far can a local model plan?

[Summary](../../../README.md#research-report) · [Every request and timing](Cases.md) · [Research history](../../../Documentation/research-history.md) · [Replay these results](#reproduce)

**Apple’s on-device model did better at choosing a complete route than at composing a plan.**
It selected the right path in 16 of 24 trials. Given a menu of individual operations, it
matched the full plan in only 6 of 60 trials through eight steps. The tasks also differed
in subject and difficulty, so these scores describe where it struggled without isolating
the effect of the menu alone.

We gave three local models **48 requests each, twice**. The first 12 asked the model to
choose between plausible tool routes. Another 30 asked it to assemble an ordered sequence
from individual operations. We then added six variants that require a second planning turn.
These measure different skills, so we score them separately.

![Replay of all three models by difficulty, including the separate nine-slot test](../../../Documentation/media/benchmark.gif)

| Model | Total passes | Passes matching the plan | Solved twice | Median | 90th percentile | Correct ≤ 5 s | Total time |
|---|---:|---:|---:|---:|---:|---:|---:|
| Apple | 26/96 | 22/96 | 13/48 | 1.89 s | 7.35 s | 26/96 | 315.10 s |
| GPT-OSS 20B | 85/96 | 85/96 | 41/48 | 4.60 s | 25.74 s | 51/96 | 914.86 s |
| GPT-OSS 120B | 84/96 | 84/96 | 42/48 | 6.54 s | 44.29 s | 32/96 | 1,287.48 s |

20B delivered the most correct answers within five seconds. 120B solved one more request
on both passes. The overall difference of one trial depends on this mix of tasks and
doesn't establish an accuracy winner. No incorrect approval prompt reached the simulated
approver across these 288 scored trials. A failure to propose a required change still fails.

## Choosing a route

The [12 requests](routes.json) ask about book editions, contributors and digest subscriptions.
The number of candidates grows with depth. For example, a book has both a new upload and
a published edition. Each has a writer and a reviewer. Membership and training can both be
“current” and disagree for the same person. A change may be allowed only under one of those
conditions. Four requests ask for information, four require a change and four must leave the
subscription untouched.

Each cell shows exact passes across both runs and median wall time per request. A hop is one
operation on the chosen route. Guard checks and readback can add tool calls.

| Hops | Candidate routes | Apple | GPT-OSS 20B | GPT-OSS 120B |
|---:|---:|---:|---:|---:|
| 2 | 5 | 4/8 · 1.23 s | 8/8 · 2.45 s | 8/8 · 2.80 s |
| 3 | 10 | 6/8 · 1.00 s | 8/8 · 3.03 s | 8/8 · 3.04 s |
| 4 | 20 | 6/8 · 1.55 s | 8/8 · 5.81 s | 8/8 · 6.14 s |
| **All** | | **16/24 · 1.53 s** | **24/24 · 4.02 s** | **24/24 · 3.27 s** |

Apple missed the same four requests twice. For example, it followed the latest upload
instead of the latest publication in `published.writer`. On the two standing questions it
selected the correct field, then attached a change condition to a read. The validator rejected
those plans even after a retry. There were no incorrect approval prompts on this track.

The two GPT-OSS models tied on correctness. Although 120B had the lower overall median,
the median of **paired** differences (120B minus 20B for each request in the same round)
was **+0.16 s**. Those statistics answer different questions. Neither establishes a reliable
speed advantage on this small set.

## Building an ordered plan

The [30 requests](sequences.json) share a catalog of 24 build artifacts and three tables.
Only the user request, schema and operation menu go to the planner initially. The fixture
host serves values on tool calls. Each level has six requests, including two possible
changes. A step is one filter, ranking or final operation in the reference plan. Several
steps can reuse a single table read or come from a single model call.

| Steps | Example | What can go wrong |
|---:|---|---|
| 2 | Add up downloads of all patches. | Counting records instead of summing downloads |
| 3 | Pin a named artifact only if its backup is verified. | Losing the name or the condition |
| 4 | Find the newest of the four largest artifacts with verified backups. | Ranking by size and age in the opposite order |
| 6 | Pin the newest eligible bundle, subject to age and size cutoffs. | Including the age boundary creates a tie and must prevent the change |
| 8 | Filter the catalog, take the five smallest, take the two most popular of those, then report the size of the older one. | Omitting or reversing a shortlist can select another artifact |

### What the extra model size bought

Through eight steps, 120B delivered one extra success over 20B in 60 trials. The 20B
model returned **34 correct results within five seconds** versus **14 for 120B**.
For the same request and pass, 120B took a median **2.43 seconds longer**.

| Model | First pass | Reversed pass | Both passes correct | Median | 90th percentile | Correct ≤ 10 s | Model calls |
|---|---:|---:|---:|---:|---:|---:|---:|
| Apple | 5/30 · 2.44 s | 5/30 · 2.52 s | 5/30 | 2.46 s | 7.23 s | 10/60 | 194 |
| GPT-OSS 20B | 29/30 · 3.53 s | 30/30 · 4.85 s | 29/30 | 4.26 s | 11.29 s | 49/60 | 62 |
| GPT-OSS 120B | 30/30 · 8.90 s | 30/30 · 7.27 s | 30/30 | 7.87 s | 13.73 s | 39/60 | 60 |

| Reference steps | Apple | GPT-OSS 20B | GPT-OSS 120B |
|---:|---:|---:|---:|
| 2 | 4/12 · 0.91 s | 12/12 · 2.71 s | 12/12 · 4.02 s |
| 3 | 2/12 · 2.42 s | 12/12 · 2.85 s | 12/12 · 5.35 s |
| 4 | 2/12 · 5.80 s | 12/12 · 3.88 s | 12/12 · 7.56 s |
| 6 | 0/12 · 4.69 s | 11/12 · 8.77 s | 12/12 · 10.86 s |
| 8 | 2/12 · 2.08 s | 12/12 · 9.56 s | 12/12 · 12.75 s |
| **All** | **10/60 · 2.46 s** | **59/60 · 4.26 s** | **60/60 · 7.87 s** |

Apple exhausted the decision budget 20 times and declined 14 times. Another 16 trials
returned an incorrect result. Six of its ten successful outcomes matched the reference
plan. The other four came from the same two requests in both runs. In `young`, the oldest
beta artifact happened to be the largest. In `refuse`, Apple tested age against 290 days
instead of 60. The incorrect condition still prevented a change. Every successful GPT-OSS
sequence through eight steps matched the reference plan.

### Where 20B first missed

> From unpinned bundles aged more than 30 days and no larger than 200 MB, pin the newest.

The six steps are to select unpinned records, restrict to bundles, require age > 30, require
size ≤ 200 MB, minimize age and pin the winner. The distinction between **more than** and
**at least** matters. At exactly 30 days, Grove and Vale tie. Excluding them leaves Amber
as the newest eligible bundle. Swift asks for permission, changes the pin and reads it back.

| Model | First pass | Reversed pass |
|---|---|---|
| GPT-OSS 20B | 34.10 s · failed after three generations | 11.29 s · pinned Amber |
| GPT-OSS 120B | 14.77 s · pinned Amber | 9.96 s · pinned Amber |

On the failed 20B run, the initial structured plan could not be decoded. Recovery selected
unpinned rows, then the model reached its response limit before completing JSON. No approval
was requested. This shows a failure under the shared generation budget. A single miss followed
by a successful rerun cannot establish a six-step limit.

### What happens beyond the first batch?

We added [six nine-step variants](continuations.json) after seeing the first 20B pass.
Each adds one eligibility condition to an eight-step request. Five answers change. The
sixth remains a required stop. The same planner can propose at most eight operations at
once, so the complete nine-step solution requires a continuation. The executor can read
the current data and send back the remaining records. The next model call must choose
one operation. The scripted checks verified that all six reference solutions can run
in two calls. A correct answer from a shorter plan still needs a separate check for
omitted constraints.

| Model | First pass | Reversed pass | Both passes combined | Median | 90th percentile |
|---|---:|---:|---:|---:|---:|
| Apple | 0/6 | 0/6 | 0/12 | 6.16 s | 7.82 s |
| GPT-OSS 20B | 0/6 | 2/6 | 2/12 | 30.23 s | 74.00 s |
| GPT-OSS 120B | 0/6 | 0/6 | 0/12 | 52.70 s | 71.82 s |

On both successful 20B trials, the model supplied eight operations, saw the surviving
records, then made one final decision. In `outer-9` it returned the size of Birch, 240 MB.
In `keep-9` it pinned Amber after approval. All ten other 20B trials and all twelve 120B
trials required recovery from an invalid initial plan. On `refuse-9`, 120B tried to
submit eight remaining operations when only a single next step was allowed.

### One extra slot

After observing the failures, we reran just the six nine-step requests once on each
model. We changed two occurrences of the same limit in a temporary copy of the Swift
planner. The response schema and validator now both allow nine operations in the first
batch. The request texts, tool data, scoring, prompts, token limit and one-step recovery
rule stayed fixed. The [control traces](capacity-1.jsonl) are separate from all two-pass totals.

| Model | Correct with eight slots | Correct with nine slots | Matched nine-step plan | Nine-slot median |
|---|---:|---:|---:|---:|
| Apple | 0/12 | 1/6 | 0/6 | 5.01 s |
| GPT-OSS 20B | 2/12 | 5/6 | 5/6 | 10.67 s |
| GPT-OSS 120B | 0/12 | 5/6 | 5/6 | 15.95 s |

20B declined `outer-9` after an invalid first plan. In `double-9`, 120B selected the
three **least downloaded** artifacts instead of the three **smallest**, returning 680
downloads instead of 970. Apple's one correct outcome came from checking age ≤ 90
instead of age < 90. The difference did not affect the 60-day-old target.

**The batch limit is a plausible contributor to the accuracy drop.** Both GPT-OSS models
improved on exactly the same six requests. One follow-up pass cannot tell us whether the
improvement would hold with different catalogs or on much longer plans. The next test
should let the planner continue with another validated batch and compare it with the
current single-step recovery on unseen requests. The production CLI is unchanged.

### What counts as a pass?

**Outcome** requires the correct operation, selected IDs, requested field, values or total,
approval trace, changes and final state. A successful write requires fresh readback.
A required stop must give the correct reason, including a tie or no match. The route track
additionally requires the exact intent, route, guard and reads. Each trial starts from the
original data. A scripted approver allows only the expected change once, so an incorrect
proposal can fail a task without changing the fixture. The benchmark never controls a live
subscription or build system.

**Reference match** is a second, stricter check on successful sequences. We compare the
executed plan with the reference, ignoring observational reads and allowing adjacent filters
to commute. Rankings must stay in order. A different but equivalent plan can miss this
check. We added this diagnostic after inspecting the fixtures, without changing the
prompts or original outcome checks.

Why keep both? We dropped one nonterminal step at a time and replayed the weakened plans.
**33 of 108 omissions** still produced the right outcome, spanning **15 of 30 requests**.
For example, dropping a backup check can be invisible when the winning artifact already has
a backup. A deep task can therefore pass for the wrong reason.

## How we ran it

- One Apple M4 Max with 128 GiB of unified memory, macOS 27.3. Apple reported AFM 3 Core
  Advanced. Ollama served `gpt-oss:20b` (`f38aa0c53da5`) and `gpt-oss:120b` (`714d86958b6e`).
  Its loaded-size snapshots were 12 GB and 64 GB respectively, with 8,192-token contexts
  and 100% GPU. We did not measure peak memory, Apple model memory, power or battery use.
- Each track used one compiled runner for all models. The [build script](build.sh) adds
  a model tag in temporary copies of the frozen runners. There are no model-specific prompts,
  tasks, retries, grading or execution rules. The clients use their native structured-output
  implementations with temperature zero and a 1,024-token response limit per generation.
- The [route planner](../Workflow.swift) uses deterministic checks and at most one repair.
  The [sequence planner](../../Adaptive/Planner.swift) uses the flexible sequence mode.
  Its first batch can contain up to eight operations. If a batch fails validation,
  subsequent decisions can supply one operation at a time within six total model turns.
  A rejected first batch therefore leaves too few turns to rebuild an eight-step plan from
  scratch. The results measure the model together with that recovery policy.
- We shuffled cases once with seed 4242, then reversed both the case order and the model
  order on the second pass. Models ran in serial blocks, Apple → 20B → 120B and then the
  reverse. Model runtimes can retain caches. These are repeated observations of the same
  prompts, not independent samples of new requests.
- The timer starts in the Python host before each trial and ends after grading. It includes
  model calls, failed attempts, repairs, dispatcher work, simulated tools, automatic approvals
  and scoring. One warmup per model, pass and track is logged separately at position zero.
  Timings exclude startup, availability checks, warmups, real service latency and human
  response time. Failures count in latency percentiles. The 90th percentile uses nearest rank.

## Reproduce

From the repository root, recompute the comparison or watch the terminal replay offline.
The saved traces contain the typed decisions, outcomes, errors, calls, prompts and timing.

| Track | First pass | Reversed pass |
|---|---|---|
| Routes | [JSONL](routes-1.jsonl) | [JSONL](routes-2.jsonl) |
| Sequences | [JSONL](sequences-1.jsonl) | [JSONL](sequences-2.jsonl) |
| Nine-step follow-up | [JSONL](continuations-1.jsonl) | [JSONL](continuations-2.jsonl) |
| Nine-slot control | [JSONL](capacity-1.jsonl) | Single pass |

```sh
study=Experiments/Workflows/Depth
python3 -B "$study/report.py"
python3 -B "$study/report.py" --cases
python3 -B "$study/replay.py" --animate
```

For offline executor checks, build on macOS 27 with the Swift 6.4 Command Line Tools.
The audit passed 73 scripted checks including warmups, denials and stale readbacks.
It tested 108 single-step omissions and reproduced all 145 completed one-generation
decisions without repair from the two- through eight-step trials.

```sh
shasum -c "$study/frozen.sha256"
sh "$study/build.sh"
python3 -B "$study/audit.py" --folder "$study"
```

For fresh inference, enable Apple Intelligence and start Ollama with both models installed.
Each run creates a new file and refuses to overwrite an existing one.

```sh
out=$(mktemp -d .build/depth/run.XXXXXX)
for track in routes sequences continuations; do
  for pass in 1 2; do
    python3 -B "$study/bench.py" "$track" --round "$pass" --out "$out" || exit 1
  done
done
python3 -B "$study/bench.py" capacity --round 1 --out "$out"
python3 -B "$study/report.py" --folder "$out"
```

To record the published results again, run `vhs "$study/results.tape"` after building.
The animation reveals saved measurements at a fixed pace. The numbers are the measured times.
