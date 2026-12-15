# Changelog

## Unreleased

`main` is ahead of tag `v0.4.0`, and the binary still reports 0.4.0. This is not a release. Differences since that tag include offline-by-default operation (`--online` to allow the network), `minie-eval` golden scenarios, and no store of Minie's own on disk.

## 0.4.0

Source release, tag `v0.4.0`. Signed and notarized binaries are not part of this release; install by building from source.

- Local actors (chat, thinker, worker, tools selector) with call vetting at every boundary.
- `append_text` for adding to a file.
- No generation or deadline limits.
- Color-coded progress log.
