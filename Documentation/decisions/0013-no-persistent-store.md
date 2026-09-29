# ADR-0013: No persistent store

**Status:** Accepted (Phase 2, 2026-09-30). Supersedes the storage parts of spec §10.1, the persistent grants of spec
§15.5 and §19, and acceptance scenario A12, until saved conversations are built.

## Context
`MinieCore` carried a SQLite store for everything spec §10.1 plans: saved conversations and their messages, facts,
artifacts, per-conversation ownership leases, session results, crash recovery and persistent permission grants. Only
three of those were in use: the dispatcher wrote a record of each session, the CLI marked sessions a crashed process
left running as interrupted, and an "always" approval was kept between runs. Nothing read the session records back,
and the chat kept its history in memory. The rest was schema, code and tests for features that do not exist.

## Decision
- **No store.** `Storage/` (`SQLiteStore`, `SQLiteDatabase`, the store protocols, `ProcessOwner`) and the `sqlite3`
  link are gone. So are the types that existed only for the store: `Conversation`, `ConversationMessage`,
  `ConversationID`, `Fact` and `FactKind`, and `conversationID` on session requests and results.
- **Approvals last at most one session.** `GrantLifetime` is `once` or `session`, and the terminal no longer offers
  `[a] always`. `NetworkConsent.persistent` and the "Always allow" network preset are gone with it.
- **No session log or crash recovery.** A crashed run leaves nothing behind to recover.
- `minie doctor` no longer reports a history store.

## Consequences
- Minie writes nothing of its own to disk; the chat's history ends with the process, as it already did. An existing
  `~/Library/Application Support/Minie/minie.sqlite` is no longer read and can be deleted.
- An approval chosen "for this session" is asked again in the next run.
- Saved conversations, when they are built, bring their own store and decide its shape then.
