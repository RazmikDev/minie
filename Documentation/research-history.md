# What I learned about Apple’s on-device model

[Research report](../README.md#research-report) · [Experiment index](../Experiments/README.md) · [CLI recordings](terminal.md)

I built Minie to test how far I could take Apple’s built-in model by changing the harness.
**Astra 6.3 powered all of my research and development on Minie.**

**Minie became more reliable when Swift kept the user's filenames and the tool's verified result.**
The harder question was whether the user wanted a change or instructions for making it.
The [latest comparison](../Experiments/Workflows/Depth/README.md) also tests longer sequences
and decisions that depend on the exact order of the steps.

## What changed in the CLI

An [early probe](phase0-results.md) confirmed that Apple's on-device model supported guided
generation in an 8,192-token window. A valid response could still name the wrong file. For
[explicit file requests](decisions/0017-literal-file-tasks.md), Minie now asks for intent,
keeps the original operands in Swift, checks permission and reports the observed result.
The full planner remains available when the short decision is inconclusive.

On the [same 20 development requests](on-device-evaluation.md), Apple went from **9/20 in
144 model calls to 20/20 in 19 calls**. The revision also passed six fresh checks covering transfers,
a collision and a preview. The preview correctly avoided a move but incorrectly described a folder
as empty. Passing the state check did not guarantee an accurate explanation.

## What the prototypes tested

These were separate experiments. Their planners are outside the default CLI.

| Question | What happened |
|---|---|
| [How should a compound file task be split?](../Experiments/FileTasks/Composition.md) | Apple passed 10/21 by choosing the next tool repeatedly, 15/21 with one plan and 20/21 when Swift retained the goal and asked focused questions. |
| [Which questions need a model?](../Experiments/FileTasks/DecisionStudy.md) | On 16 fresh requests, rules alone passed 10. Asking Apple only about remaining ambiguities passed 14 in seven calls. It still proposed a copy when asked for Finder instructions. |
| [Can new tools plug in?](../Experiments/Capabilities/README.md) | With two independently added providers, choosing intent first passed 30/32 on Apple and [32/32 on local GPT-OSS 20B](../Experiments/Capabilities/Comparison/README.md). Reversing menu order cost each model one pass. |
| [Can the model combine filters and rankings?](../Experiments/Adaptive/README.md) | On 32 work cases Apple passed 4 choosing one step at a time, 13 with flexible sequences and 22 with a structured plan designed after inspecting failures. On 16 fresh cases the structured plan passed 10 and proposed three incorrect changes. |
| [Should the model review every plan?](../Experiments/Workflows/README.md) | Rules and one optional repair passed 16/24 on Apple and 23/24 on 20B. Self-review caught 7/8 planted errors per model versus 2/8 for rules, but also rejected correct plans. |

With rules and repair, Apple passed 6/6 workflows requiring three or four tools and 0/6 controls
requiring no execution.
Only one incorrect proposal reached approval. A [separate intent check](../Experiments/Workflows/README.md#follow-up-experiments-on-the-same-cases)
improved controls to 5/6 on replay but reduced the overall score to 13/24.

**Approval and verification did different jobs.** The scripted approver blocked wrong proposals.
Reading state again caught tools that acknowledged a change without applying it.
[None of 120 fault trials](../Experiments/Capabilities/Comparison/README.md#what-protected-the-user)
reported completion. An [offline replay](../Experiments/Adaptive/README.md#offline-verification)
also reproduced the outcomes of 202 saved decisions without calling a model.

## Timing and real CLI checks

On one M4 Max, [two timed passes over 24 simulated workflows](../Experiments/Workflows/Timing.md)
gave Apple 32/48 at a median 1.58 seconds and 20B 48/48 at 2.87 seconds.
[GPT-OSS 120B](../Experiments/Workflows/Scale/README.md) passed 24/24 at 2.82 seconds in a separate
run. Warmups were excluded. These runs cannot rank the two GPT-OSS sizes by speed.

Apple returned 22 correct results within two seconds, compared with 16 for 20B. Within
five seconds that changed to 32 and 39. In the paired runs, both passed all 12 trials
requiring three or four tools. Apple missed all 12 requests that called for no execution.
20B handled all 12. Recognizing the user's intent accounted for most of the gap.

All three models passed the [four real CLI checks](terminal.md#record-a-run) once each, covering
a direct answer, file search, an approved rename and a denial. The studies used small English
fixtures. Web search was simulated. The CLI can [fetch an approved URL](on-device-evaluation.md#generalization-and-remaining-failures)
but has no search provider.

## What longer plans revealed

I then [repeated 48 harder requests](../Experiments/Workflows/Depth/Cases.md) with all three
models. Apple chose the right route in 16 of 24 trials. When it had to assemble two to eight
operations itself, it produced 10 correct outcomes in 60 trials. Only six also matched the
reference plan. In one example, checking for the oldest item happened to return the largest.
20B matched 59 plans and 120B matched all 60.

All three struggled to continue beyond the planner’s eight-operation limit. Giving the
planner [one more slot](../Experiments/Workflows/Depth/README.md#one-extra-slot) let both
GPT-OSS models match five of six nine-step plans in a separate pass. Apple matched none.
This separates two questions worth testing in future releases. Can the model preserve every
condition in a plan? Can the harness help it resume a plan after a partial result?

For the Apple model I tested, the most reliable design kept the goal, valid choices,
permissions and evidence in Swift. The GPT-OSS baselines show how much a stronger model
could improve decisions at interactive speeds on this Mac. The experiment leaves the
memory and energy cost of a comparable built-in model unknown.
