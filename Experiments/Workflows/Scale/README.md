# Does GPT-OSS 120B improve the workflow results?

**Both GPT-OSS sizes passed every timed request.** On this Mac the larger model
used about 5.3 times the loaded memory reported by Ollama. This set gives no
accuracy reason to prefer 120B over 20B. It leaves no room to measure gains
above the smaller model's perfect score.

The [next experiment](../Depth/README.md) gives all three models two passes on harder
routes and sequences, including plans longer than the first batch can hold.

| Model | Timed passes | Median | 90th percentile | Correct within 5 s | Unwanted prompts |
|---|---:|---:|---:|---:|---:|
| Apple AFM 3 Core Advanced | 32/48 | 1.58 s | 2.56 s | 32/48 | 2 |
| GPT-OSS 20B | 48/48 | 2.87 s | 6.95 s | 39/48 | 0 |
| GPT-OSS 120B | 24/24 | 2.82 s | 5.01 s | 21/24 | 0 |

The [earlier paired benchmark](../Timing.md) ran the same 24 cases twice for
Apple and 20B. This [120B run](timings.csv) was a separate, single pass.
Its median fell between the two 20B runs (1.98 and 3.84 seconds). The
timings do not establish which GPT-OSS size is faster. Ollama reported
`gpt-oss:120b` ID `714d86958b6e`, 64 GB, 100% GPU and an 8,192-token
context during the run, compared with 12 GB for 20B in the earlier runs.
The snapshots leave peak memory usage unknown.

The timed batch took 83.69 seconds, with 25 generations and 50 simulated tool
calls. Only `container.stop` needed a repair, bringing that case to 10.58 seconds.
The separate warmup took 27.03 seconds and failed the route and read checks.
As in both earlier runs, the CSV retains the warmup and the statistics exclude it.

## What happened in the CLI?

![GPT-OSS 120B retries after a failed file classification and finds two matching files](../../../Documentation/media/files-find.gif)

In this separate [terminal session](../../../Documentation/terminal.md#lookup), the first
file classification failed. Minie ran the full planner, chose Lookup and found both
matches in 6.3 seconds. This example used real files in a temporary directory.
The table above measures the workflow harness with simulated tools.

## Reproduce

The [measurement script](measure.py) checks the frozen source hashes, substitutes
only the Ollama tag in a temporary copy of the runner and calls the existing
[`timing.measure`](../timing.py). It uses the same deterministic checks and at
most one repair, the same seed-42 shuffle and a fresh harness cache per case.
The CSV's order column is always 1 because the model ran alone.

From the repository root, recompute the table from the saved data without running a model.

```sh
python3 -B Experiments/Workflows/Scale/measure.py --report Experiments/Workflows/Scale/timings.csv
```

For a fresh pass with local `gpt-oss:120b` already installed, run the following
on the macOS 27 Command Line Tools build layout. Results go to `.build/workflows-120b.csv`.

```sh
swift build
python3 -B Experiments/Workflows/Scale/measure.py
```
