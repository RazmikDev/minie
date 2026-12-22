# Minie experiments

[Research report](../README.md#research-report) · [Research history](../Documentation/research-history.md) · [Real CLI recordings](../Documentation/terminal.md)

The experiments ask how much planning to give Apple’s on-device model. Each study has its own
requests and scoring rules. Compare strategies within a study. The CLI uses the
[file handling described here](../Documentation/on-device-evaluation.md#what-changed).
The other planners are research prototypes.

## Find a study

| Question | Study | What to inspect |
|---|---|---|
| What changed in the CLI? | [Explicit file tasks](FileTasks/README.md) | [Before and after traces](../Documentation/on-device-evaluation.md#what-the-traces-showed) |
| Can smaller decisions solve compound tasks? | [Decomposition](FileTasks/Composition.md) | [Results by strategy](FileTasks/composition-results.csv) |
| Where do rules need a model? | [Targeted decisions](FileTasks/DecisionStudy.md) | [Results by strategy](FileTasks/decision-results.csv) |
| Can a new tool work without harness changes? | [Garden and lighting tools](Capabilities/README.md) | [Apple and 20B comparison](Capabilities/Comparison/README.md) |
| Can a model build an ordered plan? | [Filters, ranking and changes](Adaptive/README.md) | [Offline verification](Adaptive/README.md#offline-verification) |
| Does reviewing a plan improve it? | [Six verification strategies](Workflows/README.md) | [Deliberately introduced errors](Workflows/README.md#how-well-did-the-verifiers-detect-errors) |
| How long does a correct answer take? | [Apple and 20B paired timing](Workflows/Timing.md) | [Separate 120B run](Workflows/Scale/README.md) |
| Which tasks break as plans get longer? | [All three models](Workflows/Depth/README.md) | [Every prompt, outcome and time](Workflows/Depth/Cases.md) |

## Replay the results

From the repository root, use Python 3 to replay the three-model comparison from saved traces.
You can run these commands offline without a Mac, Apple Intelligence or Ollama.

```sh
study=Experiments/Workflows/Depth
python3 -B "$study/replay.py" --animate
python3 -B "$study/report.py"
python3 -B "$study/report.py" --cases | cmp - "$study/Cases.md"
```

The replay shows outcomes and median times at a fixed playback speed. The report validates the
traces and recomputes scores. The last command prints nothing when the generated case table
matches the published one.

![Recorded comparison of the Apple and GPT-OSS runs](../Documentation/media/benchmark.gif)

For Swift executor checks or fresh inference, follow the [build and run instructions](Workflows/Depth/README.md#reproduce).
The study uses simulated tools and approvals. For real file operations in temporary directories,
use the [CLI scenarios](../README.md#golden-scenarios).
