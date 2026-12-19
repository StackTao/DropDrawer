<p align="center">
  <img src="app/assets/dropdrawer-icon.png" alt="DropDrawer app icon" width="112" />
</p>

<h1 align="center">DropDrawer</h1>

<p align="center"><strong>Drop files into a drawer at the edge of your screen and pick them up on another device.</strong></p>

<p align="center">
  English |
  <a href="README.zh-CN.md">简体中文</a> |
  <a href="README.zh-TW.md">繁體中文</a> |
  <a href="README.ja.md">日本語</a> |
  <a href="README.ko.md">한국어</a>
</p>

<p align="center">
  <a href="https://github.com/StackTao/DropDrawer/releases"><img src="https://img.shields.io/github/v/release/StackTao/DropDrawer?include_prereleases&amp;display_name=tag&amp;sort=semver" alt="Latest release" /></a>
  <a href="https://github.com/StackTao/DropDrawer/actions/workflows/windows-installer.yml"><img src="https://github.com/StackTao/DropDrawer/actions/workflows/windows-installer.yml/badge.svg?branch=main" alt="Windows build status" /></a>
  <a href="https://github.com/StackTao/DropDrawer/actions/workflows/android-apk.yml"><img src="https://github.com/StackTao/DropDrawer/actions/workflows/android-apk.yml/badge.svg?branch=main" alt="Android build status" /></a>
  <a href="https://github.com/StackTao/DropDrawer/releases"><img src="https://img.shields.io/github/downloads/StackTao/DropDrawer/total" alt="Total release downloads" /></a>
  <a href="https://github.com/StackTao/DropDrawer/stargazers"><img src="https://img.shields.io/github/stars/StackTao/DropDrawer?style=flat&amp;logo=github" alt="GitHub stars" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License" /></a>
</p>

<p align="center">
  <a href="#see-dropdrawer-in-action">Demo</a> ·
  <a href="https://github.com/StackTao/DropDrawer/releases">Download</a> ·
  <a href="#install-the-client">Install</a> ·
  <a href="#self-host-the-server">Self-host</a> ·
  <a href="docs/ARCHITECTURE.md">Architecture (Chinese)</a> ·
  <a href="https://github.com/StackTao/DropDrawer/issues">Issues</a> ·
  <a href="LICENSE">MIT License</a>
</p>

DropDrawer is a self-hostable, cross-platform app for transferring and temporarily storing files. The desktop app gives you a drawer at the edge of your screen, and the mobile app can send and receive files, photos, and text. When both devices are online, DropDrawer tries a direct peer-to-peer connection first. Cached files stay available through your configured storage even when the source device is offline. You can also create a download link that works in a browser.

## See DropDrawer in action

**Drag a file in.** Drag a file from Finder toward the screen edge. When the drawer opens, drop it in the highlighted area. With cloud caching enabled, the uploaded file becomes available to your other devices.

![A Finder file is dragged to the screen edge, dropped into the drawer, and uploaded](docs/images/macos-drag-upload.gif)

**Pick it up on another device.** Sign in with the same account and click the download button beside the synced file. The GIF shows the file appearing in the receiving device’s Finder folder.

![The receiving DropDrawer client downloads the synced file and displays it in Finder](docs/images/macos-receive-download.gif)

<details>
<summary>Step-by-step desktop screenshots</summary>

1. The edge hint appears as you drag a file.

   ![The edge hint appears as you drag a file.](docs/images/macos-drag-hint.png)

2. The expanded drawer shows where to drop it.

   ![The expanded drawer shows where to drop it.](docs/images/macos-drop-target.png)

3. The new file appears in the drawer after uploading.

   ![The new file appears in the drawer after uploading.](docs/images/macos-upload-complete.png)

4. The downloaded file appears in the receiving folder.

   ![The downloaded file appears in the receiving folder.](docs/images/macos-download-complete.png)

**Expanded desktop drawer**

<p align="center">
  <img src="docs/images/macos-drawer.png" alt="DropDrawer’s expanded macOS edge drawer showing a synced image, PDF, and text snippet" width="368" />
</p>

</details>

### On iPhone

The iPhone drawer offers quick access to files, photos, and the clipboard. Synced items appear below, ready to download or share.

<p align="center">
  <img src="docs/images/ios-drawer.png" alt="DropDrawer on iPhone showing the file, photo, and paste buttons above synced items" width="280" />
</p>

## Features

- **Desktop edge drawer**. On macOS, Windows, and Linux (X11), drag files in and out of the drawer, move it between displays, open it with a global shortcut, paste from the clipboard, and preview images. You can also switch to a standard window.
- **Mobile transfers**. Pick files or photos, paste content, use the system share sheet, and save images to your photo library on Android and iOS. Import from the Android share menu or use “Open in DropDrawer” on iOS.
- **P2P first**. iroh QUIC tries a direct connection over the local network or the internet, with an encrypted relay when needed. Transfers support resuming, BLAKE3 integrity checks, delivery receipts, and cancellation from either device.
- **Self-hosting and offline access**. The Rust server handles accounts, device presence, and drawer sync. It supports Google Drive, Quark Drive, Baidu Netdisk, S3-compatible storage (including Cloudflare R2), WebDAV, and local server storage.
- **Share links**. Share one file or bundle several files into a single download. Recipients download in their browser. You can set a passcode, an expiration time, and a download limit, and revoke the link at any time. Administrators choose which formats preview and their size limits under **File preview** in the admin console. By default, PDFs open with continuous scrolling, zoom and text search (up to 50 MiB); images up to 20 MiB with zoom, including SVG, TIFF and HEIC; Office documents up to 20 MiB, with Word files in a page layout and tabs for multi-sheet workbooks; text up to 2 MiB (UTF-8 or GB18030), with rendered Markdown, CSV tables, a JSON tree and highlighted source code; video and audio in the browser's own player; and ZIP browsing. HTML, EPUB, 3D models and fonts are off by default on new installations. Administrators can enable them individually. Built-in viewers process files in the browser. Office layouts may differ. Range support depends on storage. Baidu and Quark require whole-file reads. Save cached previews before leaving the page. All files on one share page use a single two-hour grant. The first cloud read or LAN transfer authorization counts once. On limited shares, displaying shared text also uses that same allowance. Refreshing loses the grant. HTML is static unless interactive viewing is enabled. [Configure a separate preview site](docs/CONFIGURATION.md#交互网页预览) and the public share origin to enable interactive viewing for trusted pages. It opens in a new tab or directly in the share page in WeChat and QQ. Never enter sensitive information there.

## Install the client

| Platform | Installer or build option |
| --- | --- |
| macOS (Apple silicon) | [DMG](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-macOS-arm64.dmg) |
| macOS (Intel x64) | [DMG](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-macOS-x64.dmg) |
| Windows (x64) | [Setup.exe](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Windows-x64-Setup.exe) |
| Linux (x64, preview) | [AppImage](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Linux-x64.AppImage) · [tar.gz](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Linux-x64.tar.gz) (`./install.sh`) |
| Android | [ARM64 APK](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Android-arm64.apk) · [Universal APK](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-Android-universal.apk) |
| iOS 16.2+ | [IPA](https://github.com/StackTao/DropDrawer/releases/latest/download/DropDrawer-iOS-native-arm64-unsigned.ipa) (sign before installing) · [Local iOS testing](docs/IOS_PRIVATE.md) |

On Wayland, enable the shortcut in Preferences and approve the system prompt. If the portal is unavailable or permission is denied, the shortcut works only in the focused window. Edge docking requires X11 or XWayland.

Choose Apple silicon for M-series Macs or Intel x64 for Intel Macs. For all features, including AI delivery, use macOS 14 or later. See the [Mac build guide](docs/APP_UPDATES.md#building-and-distributing-both-mac-installers).

On Windows and Linux, upgrade manually from v0.1.26 or earlier using the [official download page](https://drop.stacktao.cn/#download). Builds with the update public key can install subsequent signed updates in the app.

### Your first transfer

For a one-off transfer on the same network, open Nearby without signing in. Ask the recipient to turn on visibility and accept the transfer.

1. Use the default service or [host a server](#self-host-the-server) reachable from both devices.
2. Sign in to the same account on both devices. For self-hosting, select **Use your own server** and enter the same address on both.
3. Drag a file into the desktop drawer or pick one on mobile. Open the drawer on the other device and download it.

To make a file available while the source device is offline, enable cloud caching and let the file finish uploading to your chosen storage.

### Send files from your AI assistant

On a computer with DropDrawer, open **Preferences → AI file delivery**. This installs the bundled skill for the current user. Keep DropDrawer running (the tray is fine), then start a new AI chat. Uploads use the active desktop account, including after switching accounts. The desktop app includes the native upload tool and needs no separate runtime.

### Install the standalone CLI and Skill

Install the CLI and Skill together on macOS, Linux or Windows (x64 and ARM64). Run the command for your system, or paste it into your AI assistant and ask it to run the command. No separate Python or Node.js installation is required.

**[Skill installation guide and per-tool commands](https://drop.stacktao.cn/?lang=en#ai-install)** · Codex / Claude Code / Cursor / Gemini CLI / OpenCode / GitHub Copilot

Since v0.1.23 the desktop and CLI installers detect existing tool configuration folders and also install into `~/.agents/skills`. To target just one tool, select it in the guide. After adding a tool, restart the desktop app or rerun the installer. On Linux, install `unzip` or `bsdtar` first.

macOS / Linux

```sh
bash -o pipefail -c 'curl -fsSL https://github.com/StackTao/DropDrawer/releases/latest/download/install-cli.sh | sh'
```

Windows PowerShell

```powershell
& ([scriptblock]::Create((Invoke-RestMethod https://github.com/StackTao/DropDrawer/releases/latest/download/install-cli.ps1)))
```

The installer prints the executable path and saves it in the Skill. Open a new AI chat after installation.

On Linux the standalone CLI lives at `~/.local/share/dropdrawer-cli/bin/dropdrawer`. Use that path for the examples below if the desktop launcher is on your PATH.

```sh
dropdrawer login
dropdrawer push --json -- "./build/My App.apk"
```

Sign in interactively. Use `login --google` for Google or `login --server https://drop.example.com` for self-hosting. The CLI snapshots the specified file and uploads it through the server to the account’s default storage. A successful receipt confirms a cloud download plan with the matching SHA-256. Other devices signed in to the same account can download it until the item expires, even after the CLI exits. Retrying the same name and content on the same CLI device reuses its existing item. If you abandon a failed upload, you can remove its pending item in the drawer.

Run `dropdrawer` for quick-start examples. Login shows the destination server and offers the sign-in methods it enables. Use `login --google --no-browser` on remote terminals. Signing in again reuses the previous server unless you pass `--server`.

`dropdrawer status` checks the current account, device session, and upload access with the server. Interactive pushes show file preparation, upload progress and cloud verification. If an upload response is lost, the CLI checks the same item before retransmitting and retries at most once.

For scripts, use `status --json` or `push --json`. Success writes JSON to stdout. Runtime errors write `error.code`, `message` and `retryable` to stderr and leave stdout empty. Exit code 4 requests sign-in and 130 indicates cancellation. Receipts include `already_available` and the server’s `expires_at`.

`dropdrawer mcp` runs the CLI as an MCP server over stdio for AI tools, with the tools `list_items`, `push_file`, `send_text` and `pull_item`. `pull_item` saves a cloud copy into `~/Downloads/DropDrawer` (or `dest_dir`) under a free name after checking its SHA-256; text items come back inline. `dropdrawer mcp --print-config` prints the `mcpServers` entry to paste into a tool's MCP settings. The tools use the account from `dropdrawer login`; `push_file` prefers the desktop app's AI file delivery when it is on.

Run the one-line installer again to upgrade. To uninstall this build, run the downloaded executable with `install --uninstall`. For a custom agent skills directory pass `install --skill-dir <directory>` and use the same directory for uninstall. Local sign-in state is preserved.

`dropdrawer logout` clears the local session token. The session file is owner-only on macOS/Linux. Windows protects the token with the current user's DPAPI.

## Self-host the server

Run Docker Compose or Cargo from the repository root. Docker Compose stores data in `deploy/data/server` by default. Running the server directly uses `./data`.

```bash
cp -n .env.example .env
# The container runs as UID 10001; on Linux, give it the data directory first.
mkdir -p deploy/data/server && sudo chown 10001:10001 deploy/data/server
# Option A: pull the prebuilt multi-arch GHCR image (fastest, no Rust compile)
docker compose --env-file .env -f deploy/docker-compose.prebuilt.yml up -d
# Option B: build from local source
docker compose --env-file .env -f deploy/docker-compose.yml up -d --build

curl -fsS http://localhost:8080/health
```

For local development, you can also run `cargo run --bin dropdrawer-server`. On other devices on the same network, enter the server host’s address, such as `http://192.168.1.10:8080`.

If `DROPDRAWER_JWT_SECRET` is not set, the server generates a random secret on first start and keeps it in `jwt_secret` next to the database. Cloud drive credentials and other stored secrets are encrypted with `DROPDRAWER_SECRET_KEY`, or with a `secret_key` file generated next to the database; back it up together with the database, because the credentials cannot be recovered without it. You can also set your own long random value. Once every account you need exists, set `DROPDRAWER_ALLOW_REGISTRATION=false` to stop new sign-ups. In production, use an HTTPS reverse proxy that supports WebSocket upgrades. For large transfers, disable proxy buffering and set the upload size limit to suit your deployment. Share link recipients need to be able to reach the server. [Prebuilt Compose](deploy/docker-compose.prebuilt.yml) · [Caddy template](deploy/reverse-proxy/Caddyfile.example) · [Nginx template](deploy/reverse-proxy/nginx.conf.example) · [Production Compose template](deploy/compose.baota.yml) · [Architecture (Chinese)](docs/ARCHITECTURE.md)

To enable Google sign-in, follow the [Google sign-in setup](docs/GOOGLE_SIGN_IN.md). Use the same Google account on each device to access the same drawer.

### Admin console

Under **My account → Passkeys**, add a passkey to sign in with your fingerprint, face or device PIN. Password and Google sign-in remain available with their existing two-step checks. Use the same HTTPS address when enrolling and signing in.

Set `DROPDRAWER_ADMIN_ENABLED=true`, create an administrator account, and open `/admin` on your server to manage users, storage, sign-in, retention, and share policies. See the [server environment reference (Chinese)](docs/CONFIGURATION.md) for account setup, Google sign-in, Turnstile, SMTP, quotas, and reverse proxy settings. Under **File preview** you can also choose preview formats and offer kkFileView, OnlyOffice Docs, a WOPI client such as Collabora Online, or a URL template such as Microsoft's online viewer as optional external viewers. Visitors confirm before sharing originals with these services. See [share page previews (Chinese)](docs/ARCHITECTURE.md#分享页预览).

## Build from source

Install stable Rust and Flutter. macOS and iOS builds require Xcode. For Windows, Android, and Linux, you can use the GitHub Actions workflows listed above.

### macOS

```bash
./scripts/build_macos_p2p.sh
(cd app && flutter pub get --enforce-lockfile && flutter run -d macos)
```

Run `./scripts/build_macos_release.sh` to create a DMG, or add `--install` to update DropDrawer in Applications. To use the global shortcut, grant Accessibility and Input Monitoring permissions when prompted.

### Linux

Install the GTK build packages (on Ubuntu or Debian: `sudo apt install clang cmake ninja-build pkg-config libgtk-3-dev libsecret-1-dev liblzma-dev libx11-dev libxfixes-dev`), then run:

```bash
cargo build --release -p p2p-core
(cd app && flutter pub get --enforce-lockfile && flutter run -d linux)
```

Run `./scripts/build_linux_release.sh` to create `dist/DropDrawer-Linux-<arch>.AppImage` and `.tar.gz`.

### iOS (Native SwiftUI)

```bash
./scripts/build_apple_p2p.sh
(cd apple && xcodegen generate)
```

Open the generated `apple/DropDrawer.xcodeproj` in Xcode and run the `DropDrawerIOS` scheme on Simulator (arm64 or x86_64) or a signed physical device. The app, Share Extension and Widget extension all need the `group.com.dropdrawer.shared` App Group.

> Legacy Flutter iOS build scripts remain available via `./scripts/build_ios_p2p.sh` and `app/ios/`.

## Project structure and contributing

| Path | Purpose |
| --- | --- |
| [app](app) | Flutter desktop (macOS / Windows / Linux) and Android client with native platform bridges |
| [apple](apple) | Native Swift / SwiftUI iOS client (`DropDrawerIOS`, `DropDrawerShareExtension`, `DropDrawerCore`) |
| [crates/server](crates/server) | Axum, SQLite, WebSocket, storage adapters, and share link downloads |
| [crates/p2p-core](crates/p2p-core) | iroh QUIC transfer engine and native FFI |
| [crates/protocol](crates/protocol) · [crates/p2p-cli](crates/p2p-cli) | Shared protocol and P2P debugging tool |
| [deploy](deploy) · [scripts](scripts) | Container deployment, installers, and platform build scripts |

Report bugs and suggest features in [GitHub Issues](https://github.com/StackTao/DropDrawer/issues). For bug reports, include your platform, version, and reproduction steps. Before submitting code, run the relevant checks from the [engineering guide (Chinese)](AGENTS.md).

```bash
cargo test --workspace
(cd app && flutter analyze && flutter test)
(cd apple/DropDrawerCore && swift test)
```

For Flutter line coverage, run `cargo build --locked -p p2p-core` and then `(cd app && python3 tool/test_coverage.py)` after fetching Flutter dependencies. This also checks the compiled Chinese and English messages against both ARB files. The report is written to `app/coverage/lcov.info`.

To test P2P independently, run `cargo run --bin dropdrawer-p2p-cli -- seed ./sample.zip` to generate a transfer ticket and a one-run token. On the receiving device, run `cargo run --bin dropdrawer-p2p-cli -- pull '<TICKET_JSON>' <TOKEN> ./received.zip`.

Join the discussion on [LINUX DO](https://linux.do/).

## Star history

<a href="https://www.star-history.com/?repos=StackTao%2FDropDrawer&amp;type=date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=StackTao/DropDrawer&amp;type=Date&amp;theme=dark" />
    <img src="https://api.star-history.com/svg?repos=StackTao/DropDrawer&amp;type=Date" alt="Star history" />
  </picture>
</a>

## License

DropDrawer is licensed under the [MIT License](LICENSE).
