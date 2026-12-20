# Bouncer for Mac

Native macOS SwiftUI menubar app (`Bouncer.app`) for [`bouncer`](https://github.com/databeets/bouncer) — the local MCP gateway in the `databeets` ecosystem.

> **Pre-release (hardening in progress; `v0.1.0` currently published):** Active security hardening against the third- and fourth-round reviews is in progress; the fourth-round fixes are on an unreleased branch awaiting verification. Do not rely on the currently published `v0.1.0` build as an unattended isolation boundary; see the [Security Model](https://github.com/databeets/bouncer#security-model) section in `bouncer`.

`Bouncer.app` runs as a lightweight `LSUIElement` menubar agent with **zero third-party Swift dependencies** and speaks HTTP/1.1 directly over `bouncer`'s local Unix domain socket (reading only `[server] socket_path` in `~/.config/databeets/bouncer.toml`, else `~/.local/state/databeets/bouncer.sock`; `BOUNCER_SOCKET`, `BOUNCER_CONFIG` and `XDG_*` in the app's environment are ignored on purpose, and only one copy of the app runs at a time) — no cookies, no TCP admin tokens, and no external libraries.

Published on GitHub at [`github.com/databeets/bouncer-mac`](https://github.com/databeets/bouncer-mac) and via Homebrew tap (`brew install --cask databeets/tap/bouncer-mac`). Developer ID code signing (for tighter macOS Keychain ACL isolation) is planned.

## Features

- **Native Menubar Companion (`MenuBarExtra`)**:
  - Uses the monochrome ajar Door template icon (`menubar-18.png` / `menubar-36@2x.png`), adapting automatically to macOS Light and Dark menu bars.
  - Displays a colored status badge dot whenever any provider needs auth, has a pending token save (`save_pending`), or reports a `discovery_error`.
  - While the popover is closed, polls `GET /health` every 10 seconds and the full `GET /admin/overview` every third poll (so a provider that needs sign-in turns the icon red within about 30 seconds); polls `/admin/overview` every 10 seconds while open. Switches to a **Stale** state after 2 consecutive poll failures instead of silently showing old data as connected. Reads the `/health` reply of both `bouncer` v0.1.1 (provider list) and v0.1.2 and later (provider count, `audit_ok`).
- **Confirmed Grant Mode Switching**:
  - Lists active grants (`name` or `grant_id`, `last_seen_client` subtitle) with a **`RO | Shadow | Live`** segmented picker backed by `PATCH /admin/grants/<id>`.
  - Raising a grant to **Live** requires inline confirmation (**Confirm Live**). Unknown grant modes decode safely without breaking overview decoding.
  - An effective mode that can run live (`live`, or `readonly`/`shadow` with `(+live rules)`) is shown as a red badge such as "read-only + live rules", with the server's full text in the tooltip.
  - A successful mode change stays on screen: the grant returned by the server is applied and an older poll that lands later cannot undo it.
- **Provider Health & OAuth Refresh**:
  - Compact per-provider status dot, expiry countdown, discovered tool count, save/discovery warning indicators, and a **Refresh** button (`POST /admin/providers/<name>/refresh`) for refreshable OAuth providers.
- **Web UI Launch & Safe Service Control**:
  - **Open Web UI** mints a single-use login code (`POST /admin/ui/login-code`) over `bouncer.sock`, strictly validates the returned loopback login URL, and opens a signed-in dashboard tab in your default browser.
  - **Service detection & confirmations:** Inspects `~/Library/LaunchAgents/` to detect custom LaunchAgents (such as `xyz.databeets.bouncer.plist` installed by `bouncer service install`) vs Homebrew (`sh.brew.bouncer.plist` / `homebrew.mxcl.bouncer.plist`). Start/Restart buttons are **hidden** when `bouncer` is not managed by Homebrew so the app never starts a competing daemon, and **Restart Service** requires inline confirmation.

## Security Hardening

- **Hardened runtime signing:** `scripts/build-app.sh` signs `build/Bouncer.app` with `codesign --force --deep --options runtime --sign -`, verifies the bundle strictly, and asserts that `codesign -dv` records the `runtime` flag.
- **Minimal child environment:** `ServiceLauncher` runs `brew services` with a fixed minimal environment (`HOME`, `PATH`, `LANG`) so inherited `DYLD_*`, `BASH_ENV`, or `HOMEBREW_*` variables cannot leak into child processes. `brew services` output is read while it runs and the command is stopped after 60 seconds. The copyable start hint is shown only for launch-agent labels matching `[A-Za-z0-9._-]+`.
- **Strict socket trust checks:** Before connecting, `UnixSocketHTTPClient` checks via `lstat` that the socket and parent directory are owned by the effective user, are not symlinks, and have no group/other permissions (`0700` dir, `0600` socket); after connecting, it verifies the peer UID matches via `getpeereid`. Enforces an overall `8.0s` request deadline and a `2 MiB` response cap.
- **Strict login URL & display sanitization:** `validateLoginURL` accepts only `http`/`https` to exact loopback (`127.0.0.1`, `localhost`, or `[::1]`) with an explicit numeric port, no userinfo/control chars/backslashes, and either `/login?code=<safe>` (no fragment) or `/#code=<safe>` (no query). Login links containing `%` are refused. `sanitizeDisplayText` strips ASCII/C1 controls, every Unicode format, line-separator and paragraph-separator character (BiDi controls, zero-width characters, tag characters) and invisible fillers, and caps length by characters and by Unicode scalars before rendering server text. Absolute paths in server error messages are shortened to the file name.
- **Sandbox deny list:** Because `0600` Unix sockets do not isolate same-user processes, any sandboxed agent must be denied `~/.local/state/databeets/bouncer.sock`, writes to `~/.local/state/databeets/`, `~/.config/databeets/` (`bouncer.toml`, `bouncer-grants.json`, the grants and refresh lock files, the Keychain lock and `.inflight` files, and the `recovery/` folder), and macOS Keychain. The exact list is in the [`bouncer` Security Model](https://github.com/databeets/bouncer#security-model).

## Architecture

```text
Package.swift (Swift 6 / macOS 14+ / zero dependencies)
├── Resources/
│   ├── Bouncer-light.icns
│   ├── Bouncer-dark.icns
│   ├── Info.plist
│   ├── menubar.svg
│   ├── menubar-18.png
│   └── menubar-36@2x.png
├── Sources/BouncerMac/
│   ├── UnixSocketHTTPClient.swift  # Pure POSIX AF_UNIX HTTP/1.1 client (lstat/getpeereid, deadline, 2 MiB cap)
│   ├── BouncerSecurity.swift       # Loopback login URL validator & display-text sanitizer
│   ├── ServiceLauncher.swift       # Homebrew vs custom LaunchAgent detection & minimal-env brew runner
│   ├── BouncerAPI.swift            # Codable models (incl. unknown GrantMode) & async admin API client
│   ├── BouncerDisplay.swift        # Cleaned row text and the effective-mode badge shown by the views
│   ├── BouncerResources.swift      # Template & app icon loader
│   ├── BouncerApp.swift            # LSUIElement MenuBarExtra & app model (stale state, light polling)
│   └── PopoverView.swift           # Compact SwiftUI popover UI (Live & Restart confirmations)
├── Tests/BouncerMacTests/
│   ├── BouncerMacTests.swift       # AF_UNIX mock socket, URL validation, launcher & JSON tests
│   ├── ServerContractTests.swift   # Decodes real replies captured from bouncer v0.1.1, a7b16f7 and the round-4 branch
│   ├── Fixtures/                   # The captured replies (raw HTTP) with a note of the server commit
│   └── …                           # HTTP client hardening, model, service, socket trust, display and sanitize tests
└── scripts/
    └── build-app.sh                # Release Bouncer.app bundler + hardened runtime ad-hoc codesign
```

## Quick Start

Requires macOS 14+ and Swift 6 command-line tools (`xcode-select --install` or Xcode).

### Build & Test

```sh
swift build
swift test
```

### Build Release `Bouncer.app`

```sh
./scripts/build-app.sh
# Outputs build/Bouncer.app (bundle ID: xyz.databeets.bouncer.mac, hardened runtime)
```

## License

[MIT](LICENSE) — Copyright (c) 2026 Dmitry Kachaev.
