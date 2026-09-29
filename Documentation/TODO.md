# TODO

Open work not yet scheduled in `implementation-plan.md`. Added 2026-09-29.

## Tools

1. **Exec for CLI commands.** `minie exec` and the agent's `run_command` exist (`ExecTool`: argument array only, no shell, every command approved, 60 s timeout; spec §15.3). Still needed: full command lines (pipes, redirects, globs, `&&`) and longer-running commands.
2. **Internet search tool.** Blocked on the provider choice and API key (Phase 0.11, plan 2.7); `minie search` still says it isn't implemented. Needs a real adapter plus the fixture adapter for tests (spec §15.5).
3. **HTTP fetch (curl/wget), maybe.** Either a native `URLSession` fetch tool with its own network permission and host grants (`HostScope`), as spec §15.5 describes, or allow `curl`/`wget` through exec and classify them as network effects. Decide which, or both.

## Tool call approval (classifier)

Classify how dangerous each actual tool call is from its resolved arguments, and ask the user when it might be.

- Likely home: `CallVetting`. It already sees every model-proposed call with resolved paths, the workspace roots and the user's request. Two gaps to close:
  - It only passes or rejects. Add a risk result (safe / ask / prohibited) that it hands on, and keep the asking itself in the dispatcher's permission path (`PermissionPrompter`, one-prompt-at-a-time slot, grants).
  - It runs only on agent calls (worker, chat, thinker), not `minie exec` or other direct CLI commands. Those still need the rules, e.g. through `effects(for:)` in each tool or `PermissionEngine`.
- Today: `PermissionEngine` decides from each tool's declared effects, so every exec call asks, whether it is `ls` or `rm -rf ~`; interpreters (`sh`, `python`, `sudo`, …) are "unknown effects" and approved once each.
- Wanted: classify each call as safe (auto-allow: `ls`, `cat`, `git status`, reads in the workspace), risky (ask: deletes, writes outside the workspace, network, `sudo`, `curl | sh`), or prohibited (hard deny). Show why in the prompt.
- Rules first. If a model helps classify, it may only raise the risk (ask instead of allow), never approve on its own; the model cannot create grants (spec §19).
- Covers every tool (exec, file changes, HTTP) and keeps the existing grant lifetimes.

## Deployment

See `deployment.md`: signed/notarized build, CLI install location, packaging.
