# Deployment

**Status (2026-09-29):** no pipeline yet. Local install only; distribution is Phase 0 item 0.12 (open) and Phase 4 of the implementation plan. The release-configuration build below is not yet verified.

## Local install

Requires macOS 27 on Apple silicon, Apple Intelligence enabled, and Swift 6.4 (Command Line Tools are enough).

```sh
swift build -c release --product minie
mkdir -p ~/.local/bin
install -m 755 .build/release/minie ~/.local/bin/minie   # or /usr/local/bin with sudo
minie doctor
```

- The binary is self-contained: no bundled resources, system `sqlite3` only.
- State lives in `~/Library/Application Support/Minie/minie.sqlite`; reinstalling the binary leaves it alone.
- The linker ad-hoc signs the binary; `minie doctor` reports "ad-hoc signed (development build)". Phase 0.6 showed this reaches the on-device model from Terminal without an app bundle.

## Distribution (TODO)

Target (spec §24): Developer ID signed, Hardened Runtime, notarized; direct download, `.pkg`, or Homebrew tap. Needs full Xcode and an Apple Developer account.

```sh
codesign --force --options runtime --timestamp \
  -s "Developer ID Application: <Name> (<TEAMID>)" .build/release/minie
ditto -c -k --keepParent .build/release/minie minie.zip
xcrun notarytool submit minie.zip --keychain-profile <profile> --wait
```

A bare executable cannot be stapled, so Gatekeeper checks notarization online on first launch; a `.pkg` or app bundle can be stapled.

Open:

1. Verify a Developer ID + Hardened Runtime + notarized binary still reaches the on-device model (rest of 0.6); record required entitlements.
2. Pick the CLI install location: `/usr/local/bin` symlink into the app bundle vs `.pkg`.
3. Signing + notarization script, installer, Homebrew tap formula (Phase 4).
