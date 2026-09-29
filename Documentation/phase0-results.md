# Phase 0 Results

Measured with a throwaway probe program (since deleted; `minie doctor` and the test suite now cover these checks). Run 2026-09-27.

## Environment

| Item | Value |
|---|---|
| OS | macOS 27.0 (26A428) |
| Toolchain | Swift 6.4, Command Line Tools only (no Xcode) |
| SDK | MacOSX 27.0 |
| Locale | en_US (region NL) — `supportsLocale()` = true |
| Model | `SystemLanguageModel.default`, variant "AFM 3 Core Advanced" |
| Hardware | Apple silicon (exact chip to be recorded by `minie doctor`) |

## Findings

| # | Experiment | Result | Consequence |
|---|---|---|---|
| 0.1 | Availability | `.available`. Unavailable reasons in SDK: `deviceNotEligible`, `appleIntelligenceNotEnabled`, `modelNotReady` | Map 1:1 to `CapabilityState.unavailable(reason)` |
| 0.2 | On-device selection | `SystemLanguageModel` and `PrivateCloudComputeLanguageModel` are distinct types; `LanguageModelSession.init(model: SystemLanguageModel = .default, …)` is typed to the on-device model | ADR-0001 |
| 0.3 | Context / tokens | `contextSize` = **8192** tokens. `tokenCount(for:)` exists for prompts, instructions, tools, schemas, transcript entries. Short prompt = 11 tokens, first call 420 ms (cold). Plan schema = 169 tokens. `Response.usage` reports input/output/cached token counts | Budget with real token counts; schemas are expensive relative to 8K — keep them small |
| 0.4 | Guided generation | Works with `DynamicGenerationSchema` (1.37 s for a 3-step plan). **`@Generable`/`@Guide` macros are not available with Command Line Tools** (no FoundationModels macro plugin) | ADR-0002: runtime schemas in `MinieModels`. Model produced 1-based `dependsOn` indices — plans must use explicit string IDs, validated deterministically |
| 0.5 | Streaming / cancel | First snapshot 700 ms, 234-char answer 1.5 s total. **Cancelling the consuming Swift task ends the stream without throwing** within ~0.1 ms; `isResponding` false immediately | Adapter must check `Task.isCancelled` after the loop and report `cancelled`, never treat it as completion |
| 0.6 | Standalone CLI access | Ad-hoc (linker) signed SwiftPM executable reaches the model from Terminal with no app bundle | Promising; Developer ID + Hardened Runtime + notarized build still to verify (needs Xcode + account) |
| 0.7 | Concurrency | Second `respond` on the same session → `concurrentRequests` programmer error. Two separate sessions concurrently: OK (673 ms) | Dispatcher enforces one generation per session; default process ceiling 1 generation stays |
| 0.8 | Tool loop | Not exercised with native `Tool`; explicit loop via dynamic schema is feasible (0.4) | ADR-0002 |
| 0.9 | Resources | Probe process: 22 MB max RSS, 9.9 MB peak footprint (model runs out of process) | Memory budget dominated by Minie itself |
| 0.10 | Process groups | Deferred to Phase 2.6 implementation with tests | — |
| 0.11 | Search provider | **Open — needs owner decision / API key** | Fixture provider used until decided |
| 0.12 | Distribution | **Open — needs Xcode + Developer ID** | — |

## Conservative limits adopted

- Context: query `contextSize` at runtime; plan against 8192 with a 25 % output reserve.
- 1 active generation per process; never overlapping requests on one `LanguageModelSession`.
- Latency thresholds (initial, to tighten on more hardware): first snapshot p95 < 1.5 s warm; cancellation stop < 100 ms.

## Blockers / open items

1. Xcode needed for app target, signed/notarized builds, `@Generable` (optional).
2. Search provider choice and credentials.
3. Lowest-supported test device not yet identified.

## Model access check (2026-09-29)

Re-checked against the macOS 27.0 SDK interface (`FoundationModels.swiftinterface`) and a probe on this Mac.

| Question | Finding | Consequence |
|---|---|---|
| Model | `SystemLanguageModel.default`: available, `contextSize` 8192 | Unchanged |
| Capabilities | vision, guidedGeneration, toolCalling = true; reasoning = false | `ContextOptions.reasoningLevel` has no effect on this model; not used |
| Generation options | `sampling` (`.greedy`, `.random(top:seed:)`, `.random(probabilityThreshold:seed:)`), `temperature`, `maximumResponseTokens`, `toolCallingMode` | Temperature 0 now selects `.greedy` explicitly; the rest stays default |
| Parallel sessions | 3 requests: 1.28 s sequential, 0.93 s in parallel (finishing at 0.40, 0.69, 0.93 s); 6 in parallel: 2.33 s, no errors, no rate limiting | The framework queues sessions itself; parallelism gains about 27 % at 3 and about 9 % at 6. Minie keeps one model slot so its own queue orders work (the reply before background work) |
| Same session twice at once | The process traps; `concurrentRequests` is not thrown to the caller | Minie creates a fresh `LanguageModelSession` per request and must never share one |
| Rate limiting | `LanguageModelError.rateLimited` carries an optional `resetDate` | The busy retry waits at least until the reset (capped at 10 s) |
| Timeouts | `LanguageModelError.timeout` exists; Minie also abandons a generation after `generationTimeout` (120 s) so the slot is freed | Both map to a transient `timeout` failure |

