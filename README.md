# Minie

A local-first assistant for the Mac terminal, running on Apple's on-device language model. It is offline by default:
nothing you ask leaves your machine, and there is no cloud fallback. With `--online` it can read web pages, each site
after you approve it.

```sh
minie                                  # interactive chat
minie "Summarize README.md"            # one request, then exit
git diff | minie "What does this change do?"
minie tools                            # every tool and how it runs under these options
minie doctor                           # capability and configuration diagnostics
```

Every request goes one way: a thinker decides in passes whether it needs tools, and a worker runs them — reading and
searching files, running commands, fetching web pages, and making file changes you approve. See
[the architecture](Documentation/agent-architecture.html) for the actors and how control flows between them.

## Requirements

- macOS 27 or later on Apple silicon, with Apple Intelligence enabled
- Swift 6.4 (the Command Line Tools are enough; Xcode is not required)

## Build and install

```sh
swift build -c release --product minie
install -m 755 .build/release/minie ~/.local/bin/minie
minie doctor
```

`minie doctor` says whether the local model is available and, if not, why. More in
[Documentation/deployment.md](Documentation/deployment.md).

## Options

| Option | Meaning |
|---|---|
| `--format text\|json` | Text streams the answer; JSON prints one final versioned result object on stdout |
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

| Module | Holds |
|---|---|
| `MinieCore` | Domain types, the dispatcher, permissions, events; Foundation only |
| `MinieModels` | The adapter to Apple's on-device model |
| `MinieTools` | Files, commands and their classifier and sandbox, web fetch, Safari, system info |
| `MinieActors` | Chat, thinker, worker, tools selector and extractor, and the messages between them |
| `MinieCLI` | The `minie` executable |
| `MinieTesting` | Fake model, tools and clock for tests |

Design decisions are recorded as ADRs in [Documentation/decisions](Documentation/decisions); the product
specification is [Documentation/spec.md](Documentation/spec.md). A change that alters a decision comes with a new ADR.

## License

[Apache License 2.0](LICENSE)
