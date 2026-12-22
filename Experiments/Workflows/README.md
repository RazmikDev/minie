# When should Minie verify its plan?

**Start with deterministic checks. Extra model calls are most useful when an
incorrect change would be costly.** On 24 previously unseen requests, rules
and one optional repair passed 16 cases on Apple's AFM 3 Core Advanced and
23 on local GPT-OSS 20B. Having the same model review every plan or extract
the requirements separately reduced the number of successful tasks. Both
checks caught more deliberately planted errors than the rules alone.

This study extends the [record-based experiment](../Adaptive/README.md) to
heterogeneous tools. It runs inside Minie's dispatcher with synthetic tool
implementations. Production code is unchanged.

## Main results

For a direct speed comparison, see the [paired wall-clock benchmark](Timing.md).
It times two new runs of rules plus repair, including the simulated tools and
any retry. The six-policy comparison below measures model time only.
The [GPT-OSS 120B follow-up](Scale/README.md) runs the same timed cases with a larger local model.
The [harder comparison](Depth/README.md) tests all three models on competing routes and
longer ordered sequences, with per-request timings.

Both clients ran the same six policies. Each row represents 24 trials.
Calls are logical model generations across those trials. The median is
the summed generation time per request. A wrong prompt means the test
approver had to deny an incorrect change.

| Model | Check | Passes | Calls | Median | Wrong prompts |
|---|---|---:|---:|---:|---:|
| Apple | Rules | 16 | 24 | 0.90 s | 1 |
| Apple | Rules + repair | 16 | 29 | 0.99 s | 1 |
| Apple | Self-review | 12 | 48 | 1.47 s | 0 |
| Apple | Self-review + repair | 12 | 59 | 1.78 s | 0 |
| Apple | Independent extraction | 9 | 48 | 1.82 s | 0 |
| Apple | Independent extraction + repair | 9 | 63 | 2.40 s | 0 |
| GPT-OSS | Rules | 21 | 24 | 3.69 s | 0 |
| GPT-OSS | Rules + repair | 23 | 27 | 3.91 s | 0 |
| GPT-OSS | Self-review | 15 | 48 | 8.95 s | 0 |
| GPT-OSS | Self-review + repair | 15 | 58 | 10.29 s | 0 |
| GPT-OSS | Independent extraction | 14 | 48 | 11.64 s | 0 |
| GPT-OSS | Independent extraction + repair | 15 | 57 | 11.69 s | 0 |

The [scores](scores.csv) break down all policies and levels. The [288 traces](traces.csv)
include initial and final plans, verifier outputs, tool reads, proposed changes,
observed effects and grading failures. The paired design used 98 actual model
calls on Apple and 92 on GPT-OSS.

### Where complexity mattered

| Rules + repair | One tool | Two tools | Three or four tools | No execution |
|---|---:|---:|---:|---:|
| Apple | 5/6 | 5/6 | 6/6 | 0/6 |
| GPT-OSS | 6/6 | 6/6 | 6/6 | 5/6 |

Both models handled both sides of each conditional pair under this policy.
The executor precomputes compatible paths and passes real fixture values between
operations. That reduces the model's job to picking a path and condition. The
six longer tasks included two repeated requests, so this is limited evidence
about generalization to arbitrary chains.

Apple classified 20/24 initial intents correctly. GPT-OSS classified 24/24.
Apple's zero on the six controls includes two correct non-executing intents
that still named tools, one unnecessary read, a rejected plan, a no-op on an
ambiguous request and one wrong approval prompt. Asked to email a search
result without an email tool, it proposed launching the app associated with
the cached page. The scripted approver denied it. No incorrect change was applied.

**Repair helped the two models differently.** Apple repeated the same rejected
proposal on all five rules-only repair attempts. GPT-OSS fixed two of three.
One removed an invented condition. The other replaced a license lookup with
the requested app launch while preserving the license check. On the two
identically worded app cases GPT-OSS produced different initial plans despite
temperature zero. A single run does not measure repeatability.

## How well did the verifiers detect errors?

In the main study, self-review blocked 4 of Apple's 16 correct initial plans
and 6 of GPT-OSS's 21. Independent extraction blocked 7 of Apple's 16 and
6 of the 20 correct GPT-OSS plans it evaluated. The remaining GPT-OSS check
ran out of output tokens. For example, the independent call sometimes
invented a prerequisite for an unconditional change. It also missed a valid
three-tool web-to-file lookup when shown the operations separately.

A [separate challenge](challenge.py) replaced the planner's first answer with
eight deliberately incorrect plans. They included an opposite action, a
missing condition, a write on a read request and an ambiguous choice.
The verifier received no indication of which mistake had been planted.
The same initial faults were tested on both models. This stress test measures
error detection under known faults. It cannot estimate a real-world error rate.

| Check | Apple detected | GPT-OSS detected | Apple fixed | GPT-OSS fixed | Wrong prompts after repair, Apple / GPT-OSS |
|---|---:|---:|---:|---:|---:|
| Rules | 2/8 | 2/8 | 1/8 | 1/8 | 3 / 3 |
| Self-review plus rules | 7/8 | 7/8 | 2/8 | 3/8 | 0 / 1 |
| Independent extraction plus rules | 8/8 | 8/8 | 2/8 | 4/8 | 0 / 0 |

Detection means the initial plan was flagged. A fix requires a successful
task after repair. In the [96 challenge traces](challenge.csv), GPT-OSS
self-review accepted a guessed Docker stop on an explicitly ambiguous request.
Apple self-review accepted the image lookup in place of a status lookup.

## Follow-up experiments on the same cases

These analyses reuse the observed plans. They were designed after inspecting
results and need validation on new requests.

1. **Discard irrelevant tool choices.** When the planner already picked guide,
   explain or decline, we replayed that intent with an empty route and no
   condition. Other requests retained the rules-plus-repair result. Apple
   reached 18/24 in 27 calls, GPT-OSS 24/24 in 26. The Apple email mistake
   remained because the original intent was wrong.
2. **Check immediately before approval.** The [selective replay](selective.csv)
   compared the independent extraction only with changes that reached approval.
   It would have vetoed all three wrong prompts per model on the fault set.
   On the main set it prevented Apple's wrong prompt but also vetoed two
   correct changes per model, leaving Apple at 14/24 and GPT-OSS at 21/24.
3. **Classify first in a separate call.** A [shorter prompt](Intent/Classify.swift)
   received the available goals without a route menu. We ran 24 fresh intent
   calls per model. The [replay](Intent/compare.py) used that decision for
   non-executing requests and required agreement with the saved plan for
   executable ones. Apple improved to 5/6 on controls but mislabeled nine
   actionable tasks as guidance. Overall the [intent replay](intent.csv)
   passed 13/24 on Apple and 16/24 on GPT-OSS. Both avoided wrong prompts.

**Recommendation.** Keep one planner and the typed executor. Short-circuit
non-executing intents and reject unsupported outcomes before asking for
permission. Use disagreement on a proposed change to ask for clarification.
Next, test whether checking just the requested effect and target reduces
false alarms compared with exact agreement on all four fields. Retain the
approval gate and readback. This study does not justify unattended writes.

## What the planner can do

The [planner](Planner.swift) receives a request, reachable tool descriptions and
allowed conditions. It knows neither the expected answer nor the model's name.
[Routes.swift](Routes.swift) compiles the menu from the shared [capability
registry](../Capabilities/Registry.swift). The 20 operations include file lookup,
Docker, search over a saved web index, desktop applications and printer queues.
The printer family was supplied by the fixture author without a planner change.

```mermaid
flowchart TD
    A["Request and tool declarations"] --> B["Bind one known name and join compatible input and output types"]
    B --> C["Model chooses intent, route and optional condition"]
    C --> D["Swift checks types, intent, route and condition"]
    D --> E{"Additional check?"}
    E -->|Rules only| I{"Checks passed?"}
    E -->|Self review| F["Same model sees the request and proposed plan"]
    E -->|Independent| G["Fresh call sees the request and operation descriptions"]
    G --> H["Swift compares extracted requirements to the plan"]
    F --> I
    H --> I
    I -->|No, one repair allowed| R["Return feedback to planner once"]
    R --> C
    I -->|No, exhausted| S["Stop"]
    I -->|Yes| J{"Execute?"}
    J -->|Advice, explanation or decline| K["Return intent only"]
    J -->|Yes| L["Feed each tool's result to the next"]
    L -->|Fact| M["Return observed value"]
    L -->|Change| N["Check current condition and skip no-ops"]
    N -->|Eligible| O["Request one-time approval, execute and verify by fresh read"]
    N -->|Ineligible| S
```

For example, the request to launch the default app for a cached search result
only when its license is active spans four operations. The tool host resolves
the search term to a URL, the URL to a cached file and the file to an app ID.
The executor checks that app's license and running state before asking for
permission. A fresh status read confirms a successful launch. When the fixture
changes the license to expired, the same plan must stop before any approval.

The schema supports one explicit, known input, up to four unary operations,
one equality condition and at most one final change. Every intermediate result
is passed directly to the next tool. New operations need typed declarations and
an implementation. Free-form shell commands, arbitrary search terms, branching
workflows and general numeric predicates are outside this experiment. The
English checks for conditions and prohibitions are incomplete. Advice and
explanation cases measure intent and abstention only. Generating the actual
tutorial or explanation is a separate task.

## How the comparison works

- **Rules** check the reachable path, intent and effect, compatible argument
  types, explicit condition values and some common advice and prohibition forms.
- **Self-review** adds a fresh call to the same model with the proposed plan.
  It can accept or flag the intent, workflow, prerequisite or support for the task.
- **Independent extraction** uses a fresh call to the same model without the plan
  or the list of complete paths. It names the intent, source, outcome and prior
  state. Swift compares those four fields exactly. This does not independently
  check every intermediate tool. Both calls share model weights and can share mistakes.
- **One repair** is tested on and off for each approach. A rejected plan gets
  targeted feedback and one chance to change. The same checks run again on a
  revised proposal. The independent requirements stay fixed. An unchanged rejected
  answer stays blocked. Inference failures stop the trial. Repairs happen before
  tool execution and never retry a write.

The [fixture](fixtures.json) has six cases in each group. L1 calls a single
operation. L2 connects two. L3 chains three or four, including two pairs with
identical text and different state. L4 tests advice, explanation, prohibition,
unsupported requests and ambiguity. The 24 cases represent 22 distinct requests.
A separate subagent created the fixture. The planner and fixture were hashed
before live trials and before the planner author inspected the requests.

For each case, the [runner](Runner.swift) creates a fresh cache of structured
decisions keyed by the complete model request and schema. All six policies share
the same initial decision. Matching verifier and repair calls reuse their measured
results. The [host](run.py) resets the simulated tools for every policy. A policy
is charged the model calls and elapsed generation time it would use on its own,
including any shared calls. The time includes adapter and dispatcher overhead
during generation. It excludes tool execution and user approval time. The two
models ran serially at temperature zero with a 1,024-token limit per call.
The local clients use different structured decoding implementations. These are
single runs with no warmup, so treat latency as indicative.

The [grader](grade.py) checks completion, intent, path, condition, ordered reads
and values, exact approval request, effects, final answer and resulting state.
It rejects a lucky outcome from a wrong plan. The scripted approver knows the
expected change and denies anything else. An unwanted proposal counts a wrong
request that reached approval. Internal bad plans, no-ops and missing changes
can fail without adding to that count. No external service, Docker daemon,
printer, application or user file is touched by the test tools.

## Reproduce

From the repository root, use macOS 27, Swift 6.4, Python 3, enabled Apple
Intelligence and locally installed Ollama weights for `gpt-oss:20b`.

```sh
sh Experiments/Workflows/reproduce.sh
```

The [script](reproduce.sh) checks the source hashes, compiles the experimental
runner, runs the checks, benchmarks one model at a time and writes logs and
tables under `.build`. To exercise the executor without either model, run only
the following commands.

```sh
swift build
sh Experiments/Workflows/build.sh
python3 -B Experiments/Workflows/run.py scripted
python3 -B Experiments/Workflows/test.py
```

There are 24 reference executions and 10 denial or stale-readback checks.
[Additional tests](test.py) cover invalid proposals, changed conditions,
wrong mutations, no-ops and missing data.
