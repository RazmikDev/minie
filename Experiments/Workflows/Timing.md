# How much extra time buys a correct result?

**GPT-OSS took 1.81 times as long at the median.** Across two paired runs
of the [workflow benchmark](README.md), Apple's median was 1.58 seconds
and GPT-OSS's was 2.87 seconds. Apple finished first on 41 of 48 pairs.
The median difference within pairs was 1.22 seconds.

Both models ran locally with deterministic checks and at most one plan
repair per request. Each saw the same 24 cases twice. The second pass
swapped which model went first on each case. The counts below are repeated
observations of the same tasks.

See the [GPT-OSS 120B follow-up](Scale/README.md) for a separate run of the same cases
and a comparison of all three models.

| Measure | Apple on-device | GPT-OSS 20B |
|---|---:|---:|
| Run 1 median | 1.36 s | 1.98 s |
| Run 2 median | 2.15 s | 3.84 s |
| Combined median | 1.58 s | 2.87 s |
| Combined 90th percentile | 2.56 s | 6.95 s |
| Median on 32 pairs both passed | 1.36 s | 2.75 s |
| Correct within 2 seconds | 22/48 | 16/48 |
| Correct within 5 seconds | 32/48 | 39/48 |
| Correct within 10 seconds | 32/48 | 47/48 |
| Correct at completion | 32/48 | 48/48 |
| Total wall time | 82.01 s | 169.91 s |
| Model calls | 58 | 50 |
| Wrong approval requests | 2 | 0 |

Across the batch, GPT-OSS cost 87.9 extra seconds and produced 16 more
passes. That works out to **5.49 extra seconds per additional pass**.
This is a batch trade-off. The time a user spends fixing an error was
not measured. A quick incorrect response contributes to the latency
statistics and earns no credit in the deadline counts.

## Where the extra time helped

| Task group | Apple passes | GPT-OSS passes | Apple median | GPT-OSS median |
|---|---:|---:|---:|---:|
| One tool | 10/12 | 12/12 | 1.77 s | 1.98 s |
| Two tools | 10/12 | 12/12 | 1.50 s | 1.95 s |
| Three or four tools | 12/12 | 12/12 | 1.39 s | 3.55 s |
| Guidance, explanation or decline | 0/12 | 12/12 | 1.89 s | 4.05 s |

For a two-second target, Apple returned more correct answers. At five
seconds the advantage shifted to GPT-OSS. Six of the eight additional
passes per run came from correctly handling requests that called for no
execution. Those tests check classification and abstention, without scoring
a written explanation. Apple's two unwanted prompts were the same unsupported
email request in each run. Both were denied by the test approver.

For Minie, this suggests testing Apple first on explicit, read-only
requests and using GPT-OSS for unclear intent or possible changes.
A router would itself have to recognize those cases. Its accuracy and
cost are unknown.

The [earlier six-policy study](README.md#main-results) reported generation-only
medians of 0.99 and 3.91 seconds for this policy, with 16 and 23 passes out
of 24. That run shared decisions across policies and used no warmup. These
new runs time fresh trials from the host, with one warmup per client.
Timing varied between runs even with the same scoring outcomes. The
experiments cannot isolate the cause or predict speed on a different Mac.

## Timing method

On this M4 Max with 128 GiB of unified memory and macOS 27.3, the clients were
Apple's AFM 3 Core Advanced and local Ollama `gpt-oss:20b` (ID `f38aa0c53da5`).
Ollama reported a loaded size of 12 GB, 100% GPU and an 8,192-token context.
We did not measure Apple's memory, peak system memory, energy or battery use.

Both runs used the same rules-plus-repair policy and 24 cases. Each model
processed one separate warmup request per run. It appears in the CSV and is
excluded from the summary. We shuffled the case order with a fixed seed and
ran the two clients serially for each case. The first client alternated by
case, with the opposite order in the [second run](timings-reverse.csv) from
the [first](timings.csv). Each request started with an empty harness cache.
Model runtimes could still retain their own caches.

The clock covers one host trial, including model calls, repair, the dispatcher,
simulated tools, automatic approvals and grading. It excludes process startup,
model availability checks, loading during warmup, real service latency and
time spent waiting for a human. The 90th percentile uses nearest rank. Matched
successes include only pairs where both clients passed the exact same case in
the same run. Failures still contribute to the overall latency figures.

To recompute the comparison from the saved data without running either model,
use the following command.

```sh
python3 -B Experiments/Workflows/timing.py --report \
  Experiments/Workflows/timings.csv Experiments/Workflows/timings-reverse.csv
```

To collect two new runs with the local models, use the commands below from
the repository root. The [timing runner](timing.py) writes to `.build` by default.

```sh
swift build
sh Experiments/Workflows/build.sh
python3 -B Experiments/Workflows/timing.py
python3 -B Experiments/Workflows/timing.py --reverse --out .build/timings-reverse.csv
python3 -B Experiments/Workflows/timing.py --report .build/timings.csv .build/timings-reverse.csv
```
