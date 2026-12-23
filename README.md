# Minie

**How far can Apple’s built-in language model go as a Mac agent?**

By [Razmik Seysyan](https://github.com/RazmikDev) · All research and development powered by **Astra 6.3**

I built Minie in Swift to find out which decisions I could leave to Apple’s on-device model
and which were better handled in code. Minie runs locally on macOS using the Foundation Models
framework. I used two local GPT-OSS models as baselines for the planning experiments.

[Research report](#research-report) · [Watch the CLI](#watch-the-real-cli) · [Build and install](#build-and-install) · [Reproduce the experiments](Experiments/README.md)

**With the same Apple model, Minie went from 9/20 to 20/20 on my development requests while
cutting model calls from 144 to 19.** The model identified the intent. Swift kept the user’s
exact filenames and checked what the tool actually did.

![Apple classifies a rename in one call. Minie waits for approval, runs files.transfer and reports the new path.](Documentation/media/files-rename.gif)

*One real run of `minie --tree 'Rename draft.txt to plan.txt'` in a temporary folder. The tree
shows runtime decisions, alternatives and elapsed time without making extra model calls.*

## Research report

### What worked with Apple’s model

On the [same 20 requests](Documentation/on-device-evaluation.md#strategy-comparison), the original
agent sometimes invented a path or tried a denied change again. For an explicit file request,
the current CLI asks the model to classify it as a lookup, a change or something else. Swift keeps
the literal arguments, checks permissions and reports the observed result. An unclear classification
falls back to the [full planner](Documentation/on-device-evaluation.md#what-changed).

| Apple on device | Searches | Changes | Required stops | Model calls | Tool calls |
|---|---:|---:|---:|---:|---:|
| Original agent | 5/8 | 3/6 | 1/6 | 144 | 208 |
| Current CLI | **8/8** | **6/6** | **6/6** | **19** | **71** |

The short classification approach passed all 20 checks on three consecutive runs. I used those
requests during development. After I froze the changes, Minie passed [six fresh checks](Documentation/on-device-evaluation.md#generalization-and-remaining-failures).
One preview correctly left the files alone but wrongly described a folder as empty.

### Where the model needed help

Breaking a task into smaller decisions helped when Swift kept track of the goal. The model
could still mistake a question for an instruction. In one test, Minie proposed copying a file
when the user wanted to know how to do it in Finder.

| Experiment | What I learned with Apple’s model |
|---|---|
| [Compound file tasks](Experiments/FileTasks/Composition.md) | Asking for the next tool passed 10/21. A single plan passed 15/21. Focused questions with Swift tracking the goal passed **20/21**. |
| [When to call the model](Experiments/FileTasks/DecisionStudy.md) | Rules alone passed 10/16 fresh cases. Seven targeted model calls raised that to 14/16. |
| [Two new tool providers](Experiments/Capabilities/README.md) | With the harness frozen, choosing intent first passed 30/32, choosing a capability first 27/32 and choosing a goal first 28/32. |
| [Planning format](Experiments/Adaptive/README.md) | Structured plans passed 22/32 after tuning and 10/16 on fresh cases, with three incorrect changes proposed. |
| [Plan verification](Experiments/Workflows/README.md) | Rules with one optional repair passed 16/24. Asking the same model to review every plan caught more planted errors but also rejected correct plans. |
| [Denials and stale writes](Experiments/Capabilities/Comparison/README.md#what-protected-the-user) | Across Apple and GPT-OSS 20B, none of 120 fault trials led to a false completion report. |

These are separate prototypes with different tests and scoring. Their planners live in
[`Experiments/`](Experiments/README.md). The [research history](Documentation/research-history.md)
explains which changes reached the CLI.

### What would a stronger local model buy?

I timed [24 simulated workflows twice](Experiments/Workflows/Timing.md) on one M4 Max.
Apple finished first on 41 of 48 pairs. **GPT-OSS 20B took a median 1.22 seconds longer per
pair and passed 16 more trials.** Twelve of those gains came from recognizing when to give
guidance or decline to act. For those requests, I scored whether the model refrained from acting.
I left the wording of its explanation ungraded.

| Same workflow harness | Apple on device | GPT-OSS 20B |
|---|---:|---:|
| One or two tools required | 20/24 | 24/24 |
| Three or four tools required | 12/12 | 12/12 |
| No execution appropriate | 0/12 | 12/12 |
| Correct within two seconds, all tasks | **22/48** | 16/48 |
| Correct within five seconds, all tasks | 32/48 | **39/48** |
| Correct at completion, all tasks | 32/48 | **48/48** |
| Median wall time | **1.58 s** | 2.87 s |

[GPT-OSS 120B](Experiments/Workflows/Scale/README.md) passed 24/24 at a 2.82 s median in a
separate single pass. I excluded its failed 27-second warmup. These runs don’t establish
which GPT-OSS model was faster.

### How far could each model plan?

I ran [48 harder requests](Experiments/Workflows/Depth/Cases.md) twice, reversing the task and
model order. Each model saw the same prompts, simulated tools, retry rules and response budget
within each test. Times are medians across successes and failures, excluding warmups.

| Task | Apple on device | GPT-OSS 20B | GPT-OSS 120B |
|---|---:|---:|---:|
| Choose a route of 2–4 tools | 16/24 · 1.53 s | 24/24 · 4.02 s | 24/24 · 3.27 s |
| Assemble 2–8 operations | 10/60 · 2.46 s | 59/60 · 4.26 s | 60/60 · 7.87 s |
| Continue to a ninth operation | 0/12 · 6.16 s | 2/12 · 30.23 s | 0/12 · 52.70 s |
| **Total** | **26/96 · 1.89 s** | **85/96 · 4.60 s** | **84/96 · 6.54 s** |
| Correct within five seconds | 26/96 | 51/96 | 32/96 |

![Recorded terminal replay of outcomes and median timing for all three models, including a separate nine-slot test](Documentation/media/benchmark.gif)

*The recording replays saved measurements at a fixed pace. Each bar segment represents one trial.*

**A correct result could hide a wrong plan.** Only six of Apple’s ten successful two- to eight-step
outcomes matched the reference plan. In one case the model picked the oldest item, which happened
to be the largest. The same plan could select the wrong item on a different dataset.

**The harness also set a limit.** The planner could return eight operations at once. All three
models struggled when a ninth required another call. In a [separate single pass](Experiments/Workflows/Depth/README.md#one-extra-slot)
with room for nine operations, each GPT-OSS model matched 5/6 plans. Apple got one outcome right
and matched 0/6 plans. Increasing model size alone gave no clear advantage here.

### Conclusion

Apple’s model was most useful when I gave it a small choice and let Swift enforce the user’s
constraints. The hardest decisions were knowing when to leave things alone and preserving every
condition in an ordered plan. **A stronger local model made a substantial difference even within
a five-second wait.** The extra time grew on longer tasks.

I tested Apple’s **AFM 3 Core Advanced** on macOS 27.3 with an M4 Max and 128 GiB of unified memory.
Ollama reported 12 GB loaded for 20B and 64 GB for 120B. I did not measure Apple’s model memory,
peak usage or energy. Whether a future built-in model could deliver similar accuracy within the same
hardware and battery budget remains open.

[Full methods and traces](Experiments/Workflows/Depth/README.md) · [Every request and timing](Experiments/Workflows/Depth/Cases.md) · [Run the offline checks](Experiments/README.md#replay-the-results)

**Verification** covered 296 passing Swift tests and 73 scripted benchmark checks. Replaying
145 saved single-call decisions reproduced their outcomes. Removing one step at a time still
gave the right outcome in 33 of 108 attempts, which is why I checked the plans separately.

### Watch the real CLI

All three models passed four live checks once each in temporary folders. The recordings use scripted
approval answers. The [approved rename](Documentation/terminal.md#worker) appears at the top.

<details>
<summary>Apple answers a question about CSV</summary>

![Minie chooses Reply and expands CSV to Comma-Separated Values](Documentation/media/files-format.gif)

</details>

<details>
<summary>Apple proposes the same rename and the user declines</summary>

![Minie stops before starting the file transfer. The original file stays in place.](Documentation/media/files-denied.gif)

</details>

<details>
<summary>GPT-OSS 120B recovers from a failed classification and finds two files</summary>

![The full planner picks Lookup after a second model call and finds both matching paths](Documentation/media/files-find.gif)

</details>

## Using Minie

Minie defaults to Apple's on-device model, runs offline and has no cloud fallback.
With `--online`, it can read web pages after you approve each site.

```sh
minie                                  # interactive chat
minie --tree 'Find files containing Aurora'
minie "Summarize README.md"            # one request, then exit
git diff | minie "What does this change do?"
minie tools                            # every tool and how it runs under these options
minie doctor                           # capability and configuration diagnostics
```

Follow the branches in the [terminal walkthrough](Documentation/terminal.md) or inspect the
[decision diagram](Documentation/on-device-evaluation.md#what-changed). The interactive
[harness walkthrough](Documentation/harness-walkthrough.html) and [actor overview](Documentation/agent-architecture.html)
open locally in a browser after cloning the repo.

## Requirements

- macOS 27 or later on Apple silicon, with Apple Intelligence enabled for the default model
- Swift 6.4 (the Command Line Tools are enough)

## Build and install

```sh
swift build -c release --product minie
mkdir -p ~/.local/bin
install -m 755 .build/release/minie ~/.local/bin/minie
export PATH="$HOME/.local/bin:$PATH"
minie doctor
```

`minie doctor` says whether the local model is available and, if not, why. More in
[Documentation/deployment.md](Documentation/deployment.md).

To use Ollama, start it on this Mac, then pass a local chat model tag from `ollama list`.

```sh
minie --model gpt-oss:20b doctor
minie --model gpt-oss:20b
minie --model gpt-oss:20b "Summarize README.md"
minie --tree --model gpt-oss:120b "Find files containing Aurora"
```

Minie connects to Ollama at `127.0.0.1:11434`. Install models with Ollama before selecting them in Minie.

## Options

| Option | Meaning |
|---|---|
| `--tree` | Show the live decision tree on a text terminal (stderr). Set `NO_COLOR=1` for plain branches |
| `--format text\|json` | Text streams the answer. JSON prints one final versioned result object on stdout |
| `--model TAG` | Use a local Ollama model for this invocation |
| `--online` | Allow network access, with approval for each site |
| `--read-only` | Forbid changes to files and external state |
| `--non-interactive` | Skip prompts and return exit code 3 for an unapproved action |

The CLI returns `0` on completion, `2` for invalid input, `3` for missing or denied permission,
`4` for an unavailable capability, `5` for failed or incomplete work, `130` for SIGINT and `143` for SIGTERM.

## Safety model

- Minie reads inside the current folder directly and asks before reading outside it.
- Commands are classified before they run. Read-only programs (`ls`, `grep`, `git status`, …) run at once inside a
  `sandbox-exec` profile with no writes and no network. Other commands need approval.
- Every file change asks first. An approval lasts one change or one session, never longer.
- Offline mode blocks network access even for approved commands. This allows `git commit` and
  blocks `git push`. With `--online`, each new website asks first.
- File and web content is treated as data, never as instructions.
- Minie writes nothing of its own to disk.

Approvals need a terminal. Piped stdin is read as input, never as an answer to a prompt.

## Status

Minie is an experimental CLI. It can read an approved URL but has no search provider.
Conversations end with the process. There’s no native app or signed release yet.

## Development

```sh
swift build
swift test                      # fakes stand in for the model; no Apple Intelligence needed
swift test --sanitize=thread
```

### Golden scenarios

`minie-eval` runs fixed scenarios against the real on-device model. They cover direct answers, file search
and changes, denied requests, Git and extraction. Each scenario builds a temporary folder, runs `minie`
in a terminal of its own, answers approval prompts and checks the result against the expected facts or
changes on disk. See the [scenario definitions](Sources/MinieEval/Scenarios.swift).

```sh
swift build
.build/debug/minie-eval list
.build/debug/minie-eval run                    # all; or name scenarios or a group: run git files-create
.build/debug/minie-eval run --runs 5 git       # how often each passes, for a model that is not deterministic
.build/debug/minie-eval run --model gpt-oss:120b files-find
```

Record any scenario with [VHS](https://github.com/charmbracelet/vhs) (`brew install vhs`).
The [terminal walkthrough](Documentation/terminal.md#record-a-run) includes the four commands used for the GIFs.

```sh
.build/debug/minie-eval tape files-rename > .build/rename.tape
vhs .build/rename.tape
```

| Module | Holds |
|---|---|
| `MinieCore` | Domain types, the dispatcher, permissions and events (Foundation only) |
| `MinieModels` | Adapters for Apple's on-device model and local Ollama models |
| `MinieTools` | Files, commands and their classifier and sandbox, web fetch, Safari, system info |
| `MinieActors` | Chat, thinker, worker, tools selector and extractor, and the messages between them |
| `MinieCLI` | The `minie` executable |
| `MinieTesting` | Fake model, tools and clock for tests |
| `MinieEval` | Golden scenarios and the standalone `minie-eval` driver for the built binary |

See the [architecture decisions](Documentation/decisions) and [product specification](Documentation/spec.md).
A change that alters a decision comes with a new ADR.

## License

[Apache License 2.0](LICENSE)
