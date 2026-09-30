# ADR-0014: A simpler execution core

**Status:** Accepted (Phase 2, 2026-09-30). Supersedes ADR-0009's optional limits; amends spec §11.1, §11.2, §15.5,
§19 and §21 as built.
Offline became the default, with approved commands confined to no network, in ADR-0015.

## Context
The dispatcher still carried mechanisms the spec planned but the product never configured: a session deadline that
paused while approvals were open, per-task budgets, a generation limit, dependencies between sibling tasks,
interactive and background priorities with anti-starvation, and a network policy with scopes and consent modes
next to the `--offline` flag. Each ran on every turn and changed nothing: no deadline or per-task budget was set,
the generation limit was `nil`, no task declared a dependency, every task was interactive, and the CLI only ever
chose "offline" or "ask". The actors carried a dozen "can we afford another generation" checks that always passed.

## Decision
- **Timeouts, not deadlines.** No session deadline and no pausing clock. Every generation, tool call and approval
  keeps its own timeout, and elapsed time is simply the session's start to its end.
- **Session counters only.** The session bounds tasks, tool calls, depth, fan-out and retries. There are no
  per-task budgets and no generation limit; generations are still counted for the trace and the result. Actors
  ask the session for one number, the tasks they may still start (`TaskContext.remainingTasks()`).
- **Children run side by side.** A group of children runs concurrently and returns one result per key. No sibling
  dependencies, so no ordering, cycle detection or session-graph validation; admission checks depth, fan-out and
  keys.
- **One queue order.** The slot pools serve waiters in arrival order.
- **Three task states.** pending, running, finished. A task is running while it waits for children or an approval.
- **Offline or ask.** `SessionPolicy.offline` is the whole network policy: offline refuses network access, and
  otherwise each site is asked for and a session grant covers its host.

## Consequences
- About 970 lines fewer: 690 in the core and the actors, the rest in the tests of the removed mechanisms.
  Cancellation, retries, timeouts and the task, tool-call, depth and fan-out limits keep their tests.
- A turn can no longer be stopped by a time or generation budget; a runaway loop is still bounded by the worker's
  five rounds, the session's task and tool-call counters and each generation's timeout.
- Search-only and approved-domains network modes, and a search provider host, come back only with a search tool.
