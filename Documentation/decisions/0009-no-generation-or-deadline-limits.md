# ADR-0009: No limit on model generations or session time

**Status:** Accepted (Phase 2, 2026-09-29). Amends spec §11.2 and §21 defaults.

**Superseded by ADR-0014:** the generation limit and the session deadline no longer exist, even as options.

## Context
Every profile capped model generations (Instant 2, Standard 12, Thorough 32) and wall-clock time (60, 180 and
600 s). The on-device model costs nothing per call, and those numbers were tunable guesses, not measured limits.
They shaped behavior indirectly: agents skipped subagents, reviews or a second round to leave room under the cap.
I wanted to measure how the system performed without those limits.

## Decision
- `ExecutionBudget.maxGenerations` and `ExecutionBudget.deadline` are optional; `nil` means unlimited. No profile
  sets them. The ledger and the deadline watchdog still enforce them when a budget sets them explicitly.
- Unlimited generations read as `Int.max` remaining, so every generation budget check passes unchanged.
- Without a deadline no watchdog runs; elapsed time is still recorded in the result.
- Still bounded: tasks, tool calls, depth, fan-out and retries per profile; each tool's own timeout; the approval
  timeout; the worker's round limit and the one-split rule. These keep loops and recursion finite.
- Profiles now differ only in how much a turn may fan out into.

## Consequences
- A turn can run as long as its work takes; Ctrl-C (cancellation) is the way to stop it.
- Budget-aware code paths (fewer subagents under a tight budget) run only when a budget is set explicitly; tests
  use `ExecutionBudget.capped` (the former Instant numbers) for them.
- Revisit once real usage shows typical and worst-case generation counts per turn.
