# ADR-0015: Offline by default

**Status:** Accepted (Phase 2, 2026-09-30). Amends spec §6.1, §15.5 and §19 as built, ADR-0010's sandbox and
ADR-0014's "offline or ask".

## Context
Minie asked before each site unless `--offline` was given. For an assistant whose promise is that nothing leaves the
Mac, the safe setting was the one you had to remember. Offline mode also blocked every command that was not
read-only, because an unsandboxed process could reach the network, so `--offline` lost `git commit`, `mkdir` and
every other approved command.

## Decision
- **Offline is the default.** `SessionPolicy.offline` defaults to true. `--online` replaces `--offline` and allows
  network access, each site after approval as before.
- **Offline means no network, not no commands.** An approved command runs under a second `sandbox-exec` profile
  (`CommandSandbox.Confinement.offline`) that denies all network access and allows writes. Read-only commands keep
  the read-only profile (no network, no writes outside the temporary folder).
- **The tool says whether it can be confined.** The classifier marks a risky command `ToolEffects.networkConfinable`
  when `sandbox-exec` is available; the permission engine blocks privileged execution offline only without it. A
  command that names a site (`curl https://…`) is still refused offline before anyone is asked.
- `--read-only` is unchanged: it blocks every unsandboxed command.

## Consequences
- `minie "Commit my changes"` works offline after approval; `git push`, `npm install` and `brew install` fail with a
  network error and need `--online`.
- Anything a command reaches over a local socket (an SSH or GPG agent, for signed commits) is denied offline too.
- Scripts that relied on network access by default need `--online`.
