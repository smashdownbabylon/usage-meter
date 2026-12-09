# UsageMeter

A small macOS menu-bar meter (SwiftUI, one source file) showing:

- **Claude plan usage:** session (5-hour) and weekly limits with reset times, the
  same figures as Claude Code's `/usage`. Polls every 2 minutes.
- **This Mac:** CPU (with a 60-second graph), memory, startup-disk use, and
  Wi-Fi/Ethernet throughput. This card can be collapsed.

The menu-bar icon shows the session percentage. The panel can open a resizable,
pinnable window.

<p>
  <img src="docs/images/panel.png" alt="UsageMeter panel with Claude limits and Mac stats" width="190">
  &nbsp;&nbsp;
  <img src="docs/images/panel-collapsed.png" alt="UsageMeter panel with the Mac card collapsed" width="190">
</p>

The figures above are made-up examples. The images were drawn by the app's own
SwiftUI code with `tools/render_screenshots.sh`, which reads nothing from your Mac
or your Claude account.

> **Unofficial.** This project is not made by or affiliated with Anthropic. It uses
> an undocumented endpoint that can change or stop working at any time.

## How it gets the Claude figures

UsageMeter borrows the sign-in that Claude Code already stores in your login
Keychain (item `Claude Code-credentials`). It reads the item with
`/usr/bin/security`, the same tool Claude Code uses, and sends the access token
only to `https://api.anthropic.com/api/oauth/usage`. It never refreshes, rewrites
or logs the sign-in. If the token has expired, using Claude Code once renews it.
You need to be signed in to Claude Code with a Claude plan (not an API key).

## Requirements

- macOS 15 or later on Apple Silicon
- Xcode or the Command Line Tools (`xcode-select --install`) for `swiftc`

## Build and install

```sh
./build.sh
```

It compiles with `swiftc`, writes `~/Applications/UsageMeter.app` (ad-hoc signed,
menu-bar only), and installs and starts the LaunchAgent `local.usage-meter.menubar`
(RunAtLoad, no KeepAlive). Rebuilding restarts it. `./build.sh --no-install` only
builds `build/UsageMeter.app`.

| Item | Path |
|---|---|
| App | `~/Applications/UsageMeter.app` |
| LaunchAgent | `~/Library/LaunchAgents/local.usage-meter.menubar.plist` |
| Logs | `~/Library/Logs/usage-meter/launchd.log` |

## Stop or remove

```sh
launchctl bootout gui/$(id -u)/local.usage-meter.menubar
rm ~/Library/LaunchAgents/local.usage-meter.menubar.plist   # stop starting at login
rm -rf ~/Applications/UsageMeter.app                         # remove the app
```

Quitting from the panel stops it until the next login.

## Known limitations

- The endpoint is undocumented; a change on Anthropic's side can break the Claude card.
- macOS may ask once whether `security` can read the Keychain item. Reading it
  through `/usr/bin/security` is meant to avoid repeat prompts after Claude Code
  renews its token; that has not yet been observed across a renewal.
- Network throughput counts only `en*` interfaces (Wi-Fi and Ethernet).

## Licence

MIT, see [LICENSE](LICENSE).
