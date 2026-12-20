# Bouncer for Mac

Native macOS SwiftUI menubar app (`Bouncer.app`) for [`bouncer`](https://github.com/databeets/bouncer) — the local MCP auth gateway in the `databeets` ecosystem.

> **Pre-release (`v0.1.1` / `v0.1.0`):** Active security hardening is in progress. Do not rely on this build as an unattended isolation boundary yet; see the [Security Model](https://github.com/databeets/bouncer#security-model) section in `bouncer`.

`Bouncer.app` runs as a lightweight `LSUIElement` menubar agent with **zero third-party Swift dependencies** and speaks HTTP/1.1 directly over `bouncer`'s local Unix domain socket (`~/.local/state/databeets/bouncer.sock`, honoring `BOUNCER_SOCKET` and `XDG_STATE_HOME`) — no cookies, no TCP admin tokens, and no external libraries.

## Features

- **Native Menubar Companion (`MenuBarExtra`)**:
  - Uses the monochrome ajar Door template icon (`menubar-18.png` / `menubar-36@2x.png`), adapting automatically to macOS Light and Dark menu bars.
  - Displays a colored status badge dot whenever any provider needs auth, has a pending token save (`save_pending`), or reports a `discovery_error`.
- **1-Click Grant Modes**:
  - Lists every active grant (`name` or `grant_id`, `last_seen_client` subtitle) with an instant **`RO | Shadow | Live`** segmented picker backed by `PATCH /admin/grants/<id>`.
- **Provider Health & OAuth Refresh**:
  - Compact per-provider status dot, expiry countdown (e.g. `23h`), discovered tool count, save/discovery warning indicators, and a 1-click **Refresh** button (`POST /admin/providers/<name>/refresh`) for refreshable OAuth providers.
- **1-Click Web UI & Service Control**:
  - **Open Web UI** mints a single-use login code (`POST /admin/ui/login-code`) over `bouncer.sock` and opens a signed-in dashboard tab in your default browser.
  - **Start / Restart Service** runs `brew services start|restart databeets/tap/bouncer`, including a clean offline state when `bouncer.sock` isn't reachable.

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
│   ├── UnixSocketHTTPClient.swift  # Pure POSIX AF_UNIX HTTP/1.1 client
│   ├── BouncerAPI.swift            # Codable models & async admin API client
│   ├── BouncerResources.swift      # Template & app icon loader
│   ├── BouncerApp.swift            # LSUIElement MenuBarExtra & app model
│   └── PopoverView.swift           # Compact SwiftUI popover UI
├── Tests/BouncerMacTests/
│   └── BouncerMacTests.swift       # AF_UNIX mock socket & JSON decoding tests
└── scripts/
    └── build-app.sh                # Release Bouncer.app bundler + ad-hoc codesign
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
# Outputs build/Bouncer.app (bundle ID: xyz.databeets.bouncer.mac)
```

## License

[MIT](LICENSE) — Copyright (c) 2026 Dmitry Kachaev.
