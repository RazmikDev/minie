# Follow a decision in the terminal

[Reply](#reply) · [Lookup](#lookup) · [Worker](#worker) · [Permission denied](#permission-denied) · [Record a run](#record-a-run)

Run `minie --tree` to watch a turn unfold. The first line tells you which model and permissions are in
effect. Follow **▶** to the route Minie took. The other rows show alternatives. Minie does not run
each one to pick a winner.

| In the tree | What happened |
|---|---|
| **Context** | Minie gathered facts such as the local time and locale. These calls count in the footer. |
| **● Thinker** | The planner classified a specific file request or made a fuller decision using context. Each model call shows its own duration. |
| **◇ Route** | The harness reports the decision and a short reason drawn from the plan or a runtime rule. |
| **◇ Moving…** | The worker proposed a tool call. It may still need permission. |
| **▸ files.transfer** | The tool started. Check the answer and reported effect to see whether it succeeded. |
| **╰─ completed** | The footer counts model calls, tool calls and elapsed time for the whole turn, including time spent waiting for approval. |

The tree reads runtime events. It uses no extra inference and shows no private model reasoning.
It writes to a terminal on stderr in text mode. The answer stays on stdout. JSON output and the
default progress display are unchanged. Use `NO_COLOR=1 minie --tree` for a monochrome view.

## Reply

```sh
minie --tree 'What does CSV stand for? Answer in one line.'
```

![Apple selects Reply and gives the expansion of CSV](media/files-format.gif)

The answer is **Comma-Separated Values**. Even this short turn took two model calls, one to choose a
route and one to write the answer. The four tools ran during setup and planning, including a directory
listing. Choosing Reply skips further lookups.

## Lookup

```sh
minie --tree --model gpt-oss:120b 'Find files containing Aurora'
```

![GPT-OSS 120B falls back to the full planner and finds two matching files](media/files-find.gif)

The short file classification failed. Minie listed the folder and tried the full planner, which chose
**Lookup**. Swift kept the exact search term and returned `notes/launch.md` and `plans/roadmap.md`.
A third file, `notes/team.md`, contained no match. The failed call is included in the 6.3-second turn.

This was a real file search in a temporary directory. The [three-model benchmark](../Experiments/Workflows/Depth/README.md)
uses simulated tools and a separate set of requests.

## Worker

```sh
minie --tree 'Rename draft.txt to plan.txt'
```

![Apple selects Worker, waits for one-time approval and moves the file](media/files-rename.gif)

Only a worker can change files. The model classified the request, Swift kept the two filenames, and
the worker asked for permission. After **y** the tree shows `files.transfer` and the resulting path.
One model call was enough.

## Permission denied

![The same rename stops at permission denied and finishes with a partial result](media/files-denied.gif)

Same request, same route, different outcome. After **n**, the turn ends as **partial**. The tool count
stays at three because only the context calls ran. The original `draft.txt` remains in place.

## Record a run

The clips use [VHS](https://github.com/charmbracelet/vhs) to record the built CLI with real local models.
The [scenario definitions](../Sources/MinieEval/Scenarios.swift) supply the request, files and approval
answer. A hidden setup step creates a temporary folder. `minie-eval drive` answers prompts after a pause.
The cover GIF starts on its result so the first frame also works as a still. Timings and model output
can vary between runs.

From the repository root, install VHS with `brew install vhs` and run the following. The Lookup clip
requires Ollama running locally with `gpt-oss:120b` installed. Omit `--model gpt-oss:120b` to record
that request with Apple instead.

```sh
swift build
.build/debug/minie-eval tape files-format > .build/reply.tape
.build/debug/minie-eval tape files-find --model gpt-oss:120b > .build/lookup.tape
.build/debug/minie-eval tape files-rename > .build/worker.tape
.build/debug/minie-eval tape files-denied > .build/denied.tape
for clip in reply lookup worker denied; do vhs ".build/$clip.tape"; done
```

Each tape writes `<scenario>.gif` in the current folder. Pass a different output path after the scenario
name to save elsewhere. To check the same tasks without recording, use the commands below. The search
check requires both matching paths in the answer, exactly those two file sources, and no mention of the
unrelated file.

```sh
.build/debug/minie-eval run files-format files-find files-rename files-denied
.build/debug/minie-eval run --model gpt-oss:20b files-format files-find files-rename files-denied
.build/debug/minie-eval run --model gpt-oss:120b files-format files-find files-rename files-denied
```

All three models passed these four checks in a single run each on an M4 Max with 128 GB of memory.
The first request (CSV) took about 5 seconds on Apple, 10 seconds on 20B and 40 seconds on 120B.
The remaining 120B requests took about 8, 5 and 5 seconds. These are elapsed times rounded by
`minie-eval`, including any model loading. We didn’t isolate loading time. The GIFs are separate runs.

[Back to Minie](../README.md) · [Explore the architecture](harness-walkthrough.html) · [On-device experiments](on-device-evaluation.md)
