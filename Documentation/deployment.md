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

- The binary is self-contained: no bundled resources and no state of its own on disk (ADR-0013). A `minie.sqlite` left in `~/Library/Application Support/Minie/` by earlier builds is no longer read and can be deleted.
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
