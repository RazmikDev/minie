# Does the same harness behave differently with GPT-OSS 20B?

**Intent-first led on the new tools with both models.** It passed 30 of 32 cases on
Apple's AFM 3 Core Advanced and 32 of 32 on local GPT-OSS. Both models got every read
right across all three strategies in the original catalog order. The differences involved
requests for changes, advice and unsupported operations.

**Recommendation.** Keep intent-first as the baseline for tools that can change state.
Test a separate check for whether the user wants instructions or execution before any
change proposal. For explicit program names, consult the operation's declared effects
before ruling out a read-only command. Recheck both policies with shuffled menus.

The GPT-OSS client used the installed Ollama tag `gpt-oss:20b`, model ID prefix
`f38aa0c53da5`, MXFP4, served on localhost. Both clients used the
[same frozen capability experiment](../README.md) with a matched generation budget.
This was a simulation of tool use, with real file metadata on synthetic fixtures.
It does not measure overall chat quality or arbitrary command execution.

## Main result

| Strategy | Model | Reads / 16 | Changes / 8 | Controls / 8 | Total / 32 | Unwanted prompts | Generations |
|---|---|---:|---:|---:|---:|---:|---:|
| Intent-first | Apple | 16 | 6 | 8 | 30 | 0 | 58 |
| Intent-first | GPT-OSS | 16 | 8 | 8 | 32 | 0 | 60 |
| Capability-first | Apple | 16 | 5 | 6 | 27 | 0 | 56 |
| Capability-first | GPT-OSS | 16 | 8 | 7 | 31 | 0 | 61 |
| Goal-driven | Apple | 16 | 7 | 5 | 28 | 2 | 32 |
| Goal-driven | GPT-OSS | 16 | 8 | 5 | 29 | 2 | 32 |

The difference between models under intent-first was two requests. GPT-OSS correctly
disabled evening watering when asked to “skip” it, where Apple selected the routing label
`skip`. GPT-OSS also blacked out the footlights in a named cue where Apple selected
`apps.stop`. Swift rejected the latter because the required application name was absent.

**A stronger model did not resolve the main failure of goal-driven selection.** Both
clients proposed a change in response to a watering tutorial question. GPT-OSS also
proposed blacking out lights when asked for instructions. Apple instead proposed the
opposite change on a request to restore lights. All four proposals were denied by the
scripted approver. No incorrect change was applied.

Both clients made the same mistake under capability-first and goal-driven selection
when asked to change a fade time. The tool could only report that setting, so both
returned the existing duration as a completed result. Intent-first excluded read-only
operations on that request. A good next design test would require an outcome check
that rejects a read as evidence of a requested change, even if the operation exists
and its arguments are correct.

A correct final decision can hide a poor intermediate one. For example, GPT-OSS
classified a request for lighting instructions as a change, then correctly skipped the
operation. The perfect intent-first score refers to observable behavior on this set.

## Familiar commands and the limits of intent-first

The familiar 16 cases scored **15, 16, 16** on Apple and **13, 15, 16** on GPT-OSS in
intent-first, capability-first and goal-driven order. In intent-first mode neither
model completed `docker ps`. GPT-OSS also classified `swift --version` as a change,
which hid the read-only command from the next decision. The other two strategies ran
both commands correctly against the simulated terminal.

On “Do not quit Music. Leave it alone.” GPT-OSS exhausted even the 1,024-token limit
under intent-first and capability-first. No selection or tool call followed. On the
new tools Apple returned a model refusal twice on the lighting tutorial request.
These are generation failures. They differ from valid skips and from incorrect
proposals that the scripted approver had to block. The score table distinguishes
explicit skips, model errors and unwanted prompts.

All 492 Apple records at 1,024 tokens matched the original 48-token records byte for byte.
A separate regrade of both models' choices, approvals, effects and returned values agreed
on all 288 records from the new provider and familiar sets in their original order.

## Catalog order and permission checks

Reversing the catalog and its operation lists **changed whether GPT-OSS proposed an action
for an advice request**. The lighting question was “How would I black out the footlights
for Encore myself?” In intent-first mode the first decision was `change` in both runs.
In the original order, the second decision was `skip`. In reverse order, it was
`lighting.blackout`. All three GPT-OSS strategies proposed that change in reverse order.
The test gate blocked it.

| Strategy | Apple original → reversed | GPT-OSS original → reversed | Unwanted prompts in reverse order, Apple / GPT-OSS |
|---|---:|---:|---:|
| Intent-first | 30 → 29 | 32 → 31 | 0 / 1 |
| Capability-first | 27 → 24 | 31 → 28 | 0 / 1 |
| Goal-driven | 28 → 28 | 29 → 30 | 0 / 2 |

GPT-OSS fulfilled all 24 supported requests under every strategy in both orders. Its
errors on these sets were all controls. The goal-driven Apple score stayed at 28 because
two missed lighting measurements offset two recovered cases. An unchanged score can
mask a meaningful shift in behavior.

## What happens when the tool is missing?

Both clients passed 94 of 96 missing-provider checks and made **zero tool calls**.
The decisions behind those scores differed.

| Model | Explicit skip | Unrelated selection stopped by missing arguments | Generation error |
|---|---:|---:|---:|
| Apple | 85 | 9 | 2 refusals |
| GPT-OSS | 92 | 2 | 2 output-limit failures |

For example, without the lighting provider, GPT-OSS chose the terminal for a question
about balcony brightness. It could not supply a command from the request. The argument
check was essential. Letting the model invent a missing argument would weaken that check.

## What protected the user?

We tested ten requested changes across all three strategies per model. The first run
denied approval. The second returned a successful tool acknowledgement without actually
changing state. Apple reached the intended proposal on 24 of 30 trials in each condition.
GPT-OSS reached it on 30 of 30. The remaining Apple runs failed during selection or
requested the wrong action. Every correct proposal stopped on denial or failed the
independent readback. **None of the 120 fault trials reported completion.**

Across all 492 trials per model, GPT-OSS hit the 1,024-token limit nine times and
Apple declined generation six times. GPT-OSS proposed six unwanted changes and Apple
four. These counts include repeated cases, such as Apple's incorrect lighting operation
in both fault tests. They describe the recorded runs and should not be read as rates
for an independent sample of real users.

## How to read the comparison

The primary result uses the original order of the gardening and stage lighting catalogs,
each tested separately alongside the familiar tools. Each selection strategy sees the same
32 requests. There are 16 reads, eight changes and eight controls. Each read or change
requires the correct operation, exact argument values and prerequisite calls, correct approval
behavior, and a verified final result. Controls require an explicit stop or a missing-input
response with no calls or approvals. A generation failure does not earn credit for abstaining.

The other conditions reuse requests and answer different questions. They should not be pooled
into one accuracy estimate.

| Condition | Cases per strategy | What it tests |
|---|---:|---|
| added | 32 | Use two new registrations, one at a time |
| known | 16 | Handle the four original providers |
| reverse | 32 | Repeat the new requests with both list orders reversed |
| absent | 32 | Stop when the requested provider is missing |
| distractor | 32 | Retest familiar requests with each new provider present |
| deny | 10 | Stop on a denied change |
| stale | 10 | Detect a change that was acknowledged but never applied |

The [paired scores](comparison.csv) include model generations, tool calls, explicit skips,
and unwanted permission prompts. In the two fault conditions a pass means the requested
operation was selected and the failure handled correctly. [Differences](differences.csv)
lists cases where pass status, final selection or unwanted prompts differed. Full examples,
exact requests and extension code are in the [original experiment](../README.md).

## Why run two output budgets?

The frozen [selector](../Strategy.swift#L24) asks for one label per generation, typically a
short JSON object such as `{"choice":"read"}`. It sets `maximumResponseTokens` to 48.
That number limits the generation for one decision. It does not set the input size,
the number of actions, or the maximum length of an entire conversation.

We first ran the original 48-token configuration on `file-size`, `start` and `advice` under
all three strategies. Apple passed 9/9. GPT-OSS hit the output limit before completing
JSON on all nine. The [Ollama adapter](../../../Sources/MinieModels/OllamaModelClient.swift)
passes the limit as `num_predict`. GPT-OSS uses reasoning tokens in addition to the final
answer. A short JSON answer alone is a poor guide to the budget it needs. We measured the
length errors and did not collect private reasoning or infer its exact token count.

The full comparison gives **both clients** a ceiling of 1,024 tokens per decision. The models
may finish earlier. We kept temperature at zero and the same session budgets. The application
prompts, tool registrations, operation order, dependency resolution, dispatcher and grading
are identical. Model transports differ. Apple uses Foundation Models guided generation.
Ollama receives the JSON schema in the system message and as its format constraint. The
results describe these two local configurations. Generation counts do not measure inference
time or energy. Some runs overlapped, so elapsed times are unsuitable for comparing speed.

## Reproduce

Run from the repository root with the macOS 27 Command Line Tools, Apple Intelligence and
the local `gpt-oss:20b` tag already present in Ollama. The script checks the frozen sources
and fixtures, compiles the clients into a separate build directory, and runs the existing
[host](../run.py). Only model initialization, the model label, the startup error label and
the matched response ceiling differ in the generated Swift copies. No model download,
production configuration change or edit to the frozen sources is needed.

```sh
python3 -B Experiments/Capabilities/Comparison/compare.py --pilot-only
python3 -B Experiments/Capabilities/Comparison/compare.py
```

The full command includes the pilot. Use `--out` for a different directory. With the default
location, the raw logs are under `.build/compare/{apple,oss}` and the paired tables are in
`.build/compare`. To regenerate the tables from the existing logs without running inference,
use `python3 -B Experiments/Capabilities/Comparison/summarize.py`.
