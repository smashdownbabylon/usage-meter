# Changelog

## 1.0.0 (2026-12-08)

First public release.

- Menu-bar meter for Claude plan limits (session and weekly) and this Mac's CPU,
  memory, disk and network.
- Reads Claude Code's sign-in through `/usr/bin/security` to avoid repeated
  Keychain prompts.
- Builds for macOS 15+ on Apple Silicon; `./build.sh --no-install` for build-only.
