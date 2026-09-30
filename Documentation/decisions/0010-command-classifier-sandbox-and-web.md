# ADR-0010: Command classifier with an OS sandbox, shell lines, and web pages

**Status:** Accepted (Phase 2, 2026-09-29). Amends spec §15.3 and §19 defaults; implements the HTTP and first browser
parts of §15.5–§15.6.
Offline became the default, with approved commands confined to no network, in ADR-0015.

## Context
Every command asked for approval the same way, `ls` and `rm -rf ~` alike, because permission was decided from the
tool's declared effects, not from the actual call. Commands took only argument arrays and stopped after 60 s. The
agent could not read the web.

## Decision
- **The classifier decides; the kernel enforces.** `CommandClassifier` reads a program and its arguments (or a
  shell line) by fixed rules. The model never classifies. There are three levels:
  - `readOnly`: a program from a SIP-protected folder (`/bin`, `/usr/bin`, …) on the reader list, with arguments
    that keep it reading. Effects are `localRead` of the paths it names plus the folder it runs in.
  - `risky`: privileged execution plus what the arguments show (deletes, writes, hosts), with reasons for the prompt.
  - `prohibited`: sudo, erasing disks, deleting the home folder, a system folder or the current folder.
- **Read-only commands run under `sandbox-exec`.** The profile denies all network access and all writes except to
  the per-user temporary folder. They need no approval inside the workspace and are allowed in `--offline` and
  `--read-only`. Spec §19 asks for OS-level enforcement before a restricted runner; `CommandSandboxTests` proves
  that writes and connections fail. Reads are not confined: the permission engine asks for paths outside the
  workspace, and `CallVetting` rejects paths the request does not name.
- **The approval decides how a command runs.** A command authorized without privileged execution always runs
  sandboxed (`ToolExecutionContext.effects`). A classification that changed after approval cannot widen it.
- **`CallVetting` applies the classifier to the model's calls.** It rejects prohibited commands and programs that
  are not installed before anyone is asked. Typed by the user (`minie exec`), prohibited commands ask once.
- **Reasons travel on `ToolEffects.reasons`.** The terminal prompt lists them, and a `permissionRequired` failure
  carries them.
- **Shell lines are their own tool.** `ShellTool` (`minie shell "LINE"`, or `run_command` with one item holding a
  whole line) runs `/bin/sh -c` with the line exactly as written.
  - `ShellLine` understands plain commands, pipes, `&&`, `||`, `;`, quoting, wildcards and file redirections.
  - Variables, substitutions, subshells, here-documents, background jobs and assignments make the line unknown,
    approved once each.
  - A line of read-only stages without file redirections runs sandboxed.
- **Timeouts per call.** `MinieTool.timeout(for:)` sets them: read-only commands 2 min, others 10 min, and
  `--timeout SECONDS` overrides. The timeout is part of the approval text.
- **Web pages.** `FetchURLTool` (`web.fetch`, `minie fetch`, agent `fetch_url`) and `BrowserPageTool`
  (`web.browser`, `--browser`, `open_page`) are external retrieval from the page's host. A session approval covers
  that host for the same tool. The browser is a separate permission.
  - Fetch: HTTPS by default. Local and private addresses are refused, also after DNS resolution and on each
    redirect. Redirects are followed only within the same site. No cookies, cache or credentials. Size and time
    limits apply, text types only. HTML becomes text outside the model.
  - Browser: `safaridriver` with a clean automation session per read, loading and reading only. It is refused
    under any network scope narrower than `any`, since subresources cannot be confined.
- `curl`, `wget`, `ssh` and the like stay commands. The classifier marks them as network access with their hosts,
  so they always ask and are blocked offline.

## Consequences
- The `web` tool group, the thinker's web-address rule and the prompts offer page reading to workers only. The
  quick path stays approval-free.
- `sandbox-exec` is deprecated by Apple. Without it nothing is classified read-only and every command asks.
  `minie doctor` reports it.
- Safari needs `safaridriver --enable` once (administrator password). Until then `open_page` fails with that step.
- Open: web search (provider choice), and a model second opinion that may only raise a command's risk.
