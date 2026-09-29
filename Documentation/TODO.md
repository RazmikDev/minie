# TODO

Open work not yet scheduled in `implementation-plan.md`. Added 2026-09-29.

## Tools

1. **Internet search tool.** Blocked on the provider choice and API key (Phase 0.11, plan 2.7); `minie search` still says it isn't implemented. Needs a real adapter plus the fixture adapter for tests (spec §15.5). Page reading exists (`fetch_url`, `open_page`, ADR-0010), so search results can be opened once there is a provider.
2. **Safari automation setup.** `open_page` / `minie fetch --browser` need `safaridriver --enable` once (administrator password); until then they fail with that instruction. Not yet exercised against a live Safari session.
3. **Model second opinion on commands, maybe.** The classifier is rules only (ADR-0010). A model check could raise a command's risk (ask instead of run), never lower it.

## Deployment

See `deployment.md`: signed/notarized build, CLI install location, packaging.
