# Minie

Minie is an experimental agent harness for exploring how much Apple's built-in language models can do on device.
It splits tasks into focused steps and tests that strategy on everyday Mac terminal work, such as finding a file,
explaining a Git diff, or making a requested edit.

The terminal assistant uses Apple's on-device model by default and can also use a local Ollama model.
It runs offline by default and has no cloud fallback. With `--online`, it can read web pages after you approve each site.

![Minie renames a file after asking for approval](Documentation/media/files-rename.gif)

```sh
minie                                  # interactive chat
minie "Summarize README.md"            # one request, then exit
git diff | minie "What does this change do?"
minie tools                            # every tool and how it runs under these options
minie doctor                           # capability and configuration diagnostics
```

For a fully specified file search or change, Minie can ask the model just for the intent, keep the exact names
you typed and show the tool's result directly. Changes still go through the normal permission checks.
Other requests use the full thinker and, when needed, a worker. See the [actor overview](Documentation/agent-architecture.html)
and the [on-device experiments](Documentation/on-device-evaluation.md) for the current flow and its limits.

## Requirements

- macOS 27 or later on Apple silicon, with Apple Intelligence enabled for the default model
- Swift 6.4 (the Command Line Tools are enough; Xcode is not required)

## Build and install

```sh
swift build -c release --product minie
install -m 755 .build/release/minie ~/.local/bin/minie
minie doctor
```

`minie doctor` says whether the local model is available and, if not, why. More in
[Documentation/deployment.md](Documentation/deployment.md).

To use Ollama, start it on this Mac, then pass a local chat model tag from `ollama list`:

```sh
minie --model gpt-oss:20b doctor
minie --model gpt-oss:20b
minie --model gpt-oss:20b "Summarize README.md"
```

Minie connects to Ollama at `127.0.0.1:11434`. Install models with Ollama before selecting them in Minie.

## Options

| Option | Meaning |
|---|---|
| `--format text\|json` | Text streams the answer; JSON prints one final versioned result object on stdout |
| `--model TAG` | Use a local Ollama model for this invocation |
| `--online` | Allow network access, each site after approval; without it Minie is offline |
| `--read-only` | Forbid changes to files and external state |
| `--non-interactive` | Never prompt; anything unapproved fails with exit code 3 |

Exit codes: `0` completed, `2` invalid input, `3` permission required or denied, `4` capability unavailable, `5`
failed or incomplete, `130` SIGINT, `143` SIGTERM.

## Safety model

- Reading inside the current folder runs at once; reading outside it asks first.
- Commands are classified before they run. Read-only programs (`ls`, `grep`, `git status`, …) run at once inside a
  `sandbox-exec` profile with no writes and no network; everything else asks first.
- Every file change asks first. An approval lasts one change or one session, never longer.
- Offline (the default), an approved command runs in a sandbox with the network denied: `git commit` works,
  `git push` does not. With `--online`, each new website asks first.
- File and web content is treated as data, never as instructions.
- Minie writes nothing of its own to disk.

Approvals need a terminal. Piped stdin is read as input, never as an answer to a prompt.

## Status

Early and in active development. Not built yet:

- internet search (reading a given page works; no search provider yet)
- saved conversations (the chat ends with the process)
- the native macOS app
- signed and notarized releases (build from source for now)

## Development

```sh
swift build
swift test                      # fakes stand in for the model; no Apple Intelligence needed
swift test --sanitize=thread
```

### Golden scenarios

`minie-eval` runs a fixed set of scenarios end to end against the real on-device model: file operations (create,
rename, update, move, a denied change), Git (history, uncommitted changes, a commit) and extraction (summarizing
notes, explaining logic in a repository). Each builds its folder, runs the `minie` binary in a terminal of its own,
answers its approval prompts, and checks what changed on disk and in Git, what was cited and which facts the reply
names — never its wording. They are declared once, in `Sources/MinieEval/Scenarios.swift`.

```sh
swift build
.build/debug/minie-eval list
.build/debug/minie-eval run                    # all; or name scenarios or a group: run git files-create
.build/debug/minie-eval run --runs 5 git       # how often each passes, for a model that is not deterministic
```

The same scenarios record the promo clips with [VHS](https://github.com/charmbracelet/vhs) (`brew install vhs`):

```sh
.build/debug/minie-eval tape git-commit > git-commit.tape && vhs git-commit.tape   # writes git-commit.gif
```

| Module | Holds |
|---|---|
| `MinieCore` | Domain types, the dispatcher, permissions, events; Foundation only |
| `MinieModels` | The adapter to Apple's on-device model |
| `MinieTools` | Files, commands and their classifier and sandbox, web fetch, Safari, system info |
| `MinieActors` | Chat, thinker, worker, tools selector and extractor, and the messages between them |
| `MinieCLI` | The `minie` executable |
| `MinieTesting` | Fake model, tools and clock for tests |
| `MinieEval` | The golden scenarios and `minie-eval`; drives the built binary, imports no Minie module |

Design decisions are recorded as ADRs in [Documentation/decisions](Documentation/decisions); the product
specification is [Documentation/spec.md](Documentation/spec.md). A change that alters a decision comes with a new ADR.

## License

[Apache License 2.0](LICENSE)
