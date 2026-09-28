# ADR-0001: On-device model only

**Status:** Accepted (Phase 0)

## Context
Spec §7.1 requires an explicitly on-device model; Private Cloud Compute counts as cloud inference. The macOS 27 SDK exposes `SystemLanguageModel` (on-device) and `PrivateCloudComputeLanguageModel` (server) as separate types conforming to `LanguageModel`.

## Decision
- `MinieModels` constructs `LanguageModelSession` only with a value statically typed `SystemLanguageModel`. It never accepts `some LanguageModel` / `any LanguageModel` from callers.
- `PrivateCloudComputeLanguageModel` must not appear anywhere in `Sources/`. A test enforces this.
- Any future cloud provider is a separate, explicitly configured adapter (spec §7.1, §20).

## Consequences
Local-only execution is guaranteed by types, not by configuration.
