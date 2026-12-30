# XunCode

[![License](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](https://opensource.org/licenses/Apache-2.0)
[![Build APK](https://github.com/H4F8/XunCode/actions/workflows/build.yml/badge.svg)](https://github.com/H4F8/XunCode/actions/workflows/build.yml)

> **Open-source code editor for Android.** Built with Flutter and the CodeMirror 6 / Monaco Editor engines. Free to use, modify, and contribute. Licensed under [Apache-2.0](LICENSE).

## Screenshots

<p align="center">
  <a href="docs/screenshots/phone.png"><img src="docs/screenshots/phone.png" width="22%" alt="XunCode on a phone with recent files, projects and bottom navigation"></a>
  &nbsp;
  <a href="docs/screenshots/tablet.png"><img src="docs/screenshots/tablet.png" width="71%" alt="XunCode on a tablet with recent files beside an expanded project tree"></a>
</p>

The home screen stacks recent files and projects on phones. Wider windows show both lists side by side. These Flutter previews use sample projects. Select either image for the full resolution.

### Editor, terminal and plugins

<p align="center">
  <a href="docs/screenshots/editor.png"><img src="docs/screenshots/editor.png" width="31%" alt="Editing habits.js in CodeMirror with three open tabs"></a>
  <a href="docs/screenshots/terminal.png"><img src="docs/screenshots/terminal.png" width="31%" alt="Running the JavaScript example in the terminal panel"></a>
  <a href="docs/screenshots/plugins.png"><img src="docs/screenshots/plugins.png" width="31%" alt="Plugin marketplace with a sample catalog"></a>
</p>

### Files and workspace search

![Tablet editor with the Orchid project open in the file explorer](docs/screenshots/explorer.png)

![Workspace search results for habit beside the JavaScript source](docs/screenshots/search.png)

### Settings, languages and proxy

<p align="center">
  <a href="docs/screenshots/settings.png"><img src="docs/screenshots/settings.png" width="31%" alt="Editor appearance and code completion settings"></a>
  <a href="docs/screenshots/languages.png"><img src="docs/screenshots/languages.png" width="31%" alt="Built-in language installers"></a>
  <a href="docs/screenshots/proxy.png"><img src="docs/screenshots/proxy.png" width="31%" alt="Network proxy configuration"></a>
</p>

*These desktop-rendered previews combine Flutter screens with CodeMirror and xterm.js. The project, shell session and marketplace catalog use demonstration data.*

## Overview

XunCode is a native Android code editor that brings a desktop-like editing experience to mobile devices. It combines the Monaco Editor (the same engine powering Visual Studio Code) with a plugin ecosystem, an embedded terminal backed by a native Rust engine, and deep customization options.

## Real feature set

### Editor
- **Monaco Editor** — syntax highlighting, bracket matching, auto-indentation, and minimap for 25+ languages including JavaScript, TypeScript, Python, Dart, Go, Rust, C/C++, Java, Kotlin, PHP, Ruby, Lua, HTML, CSS, SCSS, JSON, YAML, Markdown, Shell, SQL, Swift, and XML.
- **Settings** — configurable font size, font family, tab size, word wrap, auto-save, and completion behavior.
- **File tabs** — open multiple files, switch between them, and track unsaved changes.
- **Project sidebar** — browse the projects directory, open files, and navigate the workspace.

### Terminal (native Rust engine)
- **Rust PTY core** — [`xuncode-core`](https://github.com/H4F8/xuncode-core) (checked out as the `mobile_core/` submodule) is compiled to `libxuncode_core.so` and loaded via JNI. It opens a real PTY (`posix_openpt` + `fork`/`setsid`/`TIOCSCTTY`), pumps raw bytes without `BufferedReader`/char decoding, decodes UTF-8 incrementally and resizes with `TIOCSWINSZ` + `SIGWINCH`. No AXS server, no WebSocket relay, no artificial startup sleeps.
- **proot + Alpine Linux** — a full user-space Linux environment (no root required), started by the Rust engine with the bundled `libproot.so` and loaders.
- **Fallback shell** — if Alpine is not installed or PRoot fails, the app falls back to `/system/bin/sh` (also over a PTY).
- **Multiple tabs** — open several terminal sessions at once.
- **On-screen keys** — quick-access row for Ctrl, Esc, Tab, arrow keys, and common symbols.

### Network
- **Proxy support** — HTTP/HTTPS and SOCKS5 proxies in *Settings → Network → Proxy*: host, port, optional username/password, connection test. Applied to the marketplace, reviews, plugin installs, update checks/APK downloads, runtime downloads, GitHub sign-in, package registry search, and plugin HTTP requests. SOCKS5 supports RFC 1929 auth and resolves DNS names on the proxy side.
- **Git repository sync** — *Settings → Sync → Git repository sync*: bind a project folder to a GitHub repository and compare / download / upload changes. Uses the GitHub REST Git Data API (blobs, trees, commits, refs) with the secure GitHub token — no bundled libgit2.

### Plugins
- **Acode compatibility** — [Supported APIs and limitations](docs/ACODE_COMPAT.md) cover command registration, file operations and editor events.
- **GitHub-based plugins** — install any public repository that contains `plugin.json` + `main.js`.
- **Sandboxed execution** — plugins run inside an isolated `HeadlessInAppWebView` with a permission model.
- **Plugin API** — JavaScript API covering editor access, file system, HTTP requests, terminal/process execution, settings, storage, workspace search, and UI prompts.
- **Marketplace** — browse and install plugins from the built-in catalog, with ratings and community reviews.

### Customization
- **UI language packs** — Russian and English are bundled; additional languages can be added by placing `.txt` files in `Shared/XunCode/Languages/`. The User Agreement text is stored in the same language file (`legal.text`), so community translations cover the whole interface.
- **Language / runtime installer** — download and install development runtimes such as Python, Node.js, Go, Rust, Ruby, Lua, PHP, Java, or any custom URL.
- **Theme** — VS Code Dark+-inspired color theme with a consistent visual style across the app.

### Platforms
- **Android** — the only target. Minimum SDK 26, recommended Android 10+ (API 29+), arm64-v8a. Native binaries (`libproot.so`, loaders, `libxuncode_core.so`) are shipped in `jniLibs/arm64-v8a/`.

### Marketplace backend (Rust on Vercel)
- **Rust / axum server** in `market/` — deployed as a single Vercel Function using the official Rust runtime (`vercel_runtime`). The same router serves the marketplace API (`/api/plugins/*`, `/api/admin/*`, `/api/ideas/*`, `/api/reports/*`, `/api/auth/*`) and the embedded web UI (`/`, `/admin`) at <https://xuncode-market.vercel.app>.
- **Storage** — local JSON files for development, or Upstash Redis REST (`UPSTASH_REDIS_REST_URL` / `UPSTASH_REDIS_REST_TOKEN`) in production, with gzip/brotli-compatible value encoding.
- **Auth** — GitHub OAuth sessions and raw GitHub tokens; admin access is granted via `ADMIN_API_KEY` or logins listed in `ADMIN_GITHUB_LOGINS`.
- Details and deployment: [market/README.md](market/README.md).

### Smart updates (GitHub Releases)
XunCode has a self-contained update engine with no backend: everything is driven by the release notes published in the [H4F8 releases](https://github.com/H4F8/XunCode/releases).

- **Soft update** — a new feature release shows a red badge on the Settings gear and inside *Settings → Software Update*. Opening the dialog shows the release changelog rendered as Markdown; closing it silences the badge until the next release.
- **Hard update** — for critical security fixes the first line of the release body contains a marker:
  ```
  [HARD UPDATE: GITHUB, RUSTORE]
  ```
  The listed install sources get their IDE fully blocked by a full-screen warning with the developer's changelog text; the Back button exits the app entirely.
- **In-app auto-download & install** — for GitHub builds, updating downloads the release APK in the background with a progress dialog, then launches the system installer through a `FileProvider`. If the “Install unknown apps” permission is missing, the dialog opens the system settings screen and lets the user retry. If the download fails or the release has no APK asset, the app falls back to the browser/release page. RuStore builds open the XunCode page inside the RuStore app.
- **Install-source detection** — on Android the app detects whether it was installed from RuStore (`ru.vk.store`) or elsewhere (GitHub APK / sideload) via `PackageManager.getInstallSourceInfo()`. While a build is still under RuStore moderation, simply omit `RUSTORE` from the marker — store users will only see the soft badge until you edit the release text.
- **Offline-first safety** — if the network is unavailable or GitHub is unreachable, the check silently fails and the editor keeps working offline. No update logic ever blocks an offline user.

## Requirements

| Requirement | Minimum version |
|-------------|-----------------|
| Android (non-root) | API 26 (Android 8.0), arm64-v8a |
| Flutter | 3.44.8 (CI) / 3.24.5+ |
| Dart | 3.3.0 or newer |
| Rust (for `mobile_core/`) | stable + `cargo-ndk` |
| Android NDK | 28.2.13676358 |

## Install

Download the latest APKs from [GitHub Releases](https://github.com/H4F8/XunCode/releases) or grab CI artifacts from the [Actions tab](https://github.com/H4F8/XunCode/actions).

## Build from source

```sh
git clone --recursive https://github.com/H4F8/XunCode.git
cd XunCode
# If the repository was cloned without --recursive:
# git submodule update --init --recursive

# Bundle CodeMirror 6 and Monaco Editor assets
npm install && npm run build:editors

# (Optional) Bundle Alpine rootfs into the APK
# Skip this to let the app download rootfs on first launch.
./scripts/bundle-rootfs.sh aarch64

# Build the Rust terminal core and place it into jniLibs
rustup target add aarch64-linux-android
cargo install cargo-ndk
cargo test --manifest-path mobile_core/Cargo.toml
cargo ndk -t arm64-v8a -o android/app/src/main/jniLibs build --release --manifest-path mobile_core/Cargo.toml

# Fetch Flutter dependencies
flutter pub get

# Generate launcher icons
dart run flutter_launcher_icons

# Android debug APK
flutter build apk --debug

# Marketplace backend (Rust)
cd market
cargo test
cargo run --release
```

For the release Android APK you will need a signing keystore. The CI signs release APKs automatically from repository secrets:

| Secret | Meaning |
|--------|---------|
| `KEYSTORE_BASE64` | your keystore file, base64-encoded |
| `KEYSTORE_PASSWORD` | keystore password |
| `KEY_ALIAS` | key alias inside the keystore |
| `KEY_PASSWORD` | key password |

Generate a keystore once and put it into secrets:

```sh
keytool -genkey -v -keystore upload-keystore.jks \
  -keyalg RSA -keysize 2048 -validity 10000 -alias xuncode
base64 -w0 upload-keystore.jks   # Linux; macOS: base64 -i upload-keystore.jks
```

Then add the four secrets in *Settings → Secrets and variables → Actions*. If `KEYSTORE_BASE64` is missing, CI falls back to debug signing with a warning — never publish such an APK.

For local release builds you can instead create `android/key.properties`:

```properties
storeFile=/absolute/path/upload-keystore.jks
storePassword=***
keyAlias=xuncode
keyPassword=***
```

`key.properties` and any `*.jks` must never be committed (already gitignored).

## Project layout

```
XunCode/
├── android/            # Android Kotlin code, manifest, JNI bridge, native libs
├── assets/             # Monaco Editor bundle, languages, terminal xterm, plugin examples
├── docs/               # Plugin API documentation
├── lib/                # Dart/Flutter source code
├── market/             # Rust marketplace backend (axum on Vercel + Upstash Redis)
├── mobile_core/        # Submodule: H4F8/xuncode-core (Rust core: PTY, fs/search, archives)
├── scripts/            # Monaco bundling and build helpers
├── test/               # Flutter unit tests
├── .github/workflows/  # GitHub Actions CI
├── pubspec.yaml
└── README.md
```

## Publishing a release (for maintainers)

1. Push a tag / create a Release in the repo and attach the built APK asset.
2. For a regular release write free-form Markdown — users get the soft badge.
3. For a critical release make the **first line** of the body:
   ```
   [HARD UPDATE: GITHUB]
   ```
   Add `RUSTORE` to the list only after the build passes moderation, then just edit the release text — the block activates instantly for store users.

## Plugin API

See the full reference in [docs/plugin-api.md](docs/plugin-api.md). Example plugins are located in [example-plugins/](example-plugins/).

## Contributing

Pull requests, bug reports, and feature ideas are welcome.

- GitHub: [@H4F8](https://github.com/H4F8)
- Dev channel: [t.me/XunKal1Dev](https://t.me/XunKal1Dev)
- Community: [t.me/GodPassTGK](https://t.me/GodPassTGK)

## Acknowledgments

- **Alpine Linux** — lightweight Linux for the terminal: [alpinelinux.org](https://alpinelinux.org)
- **Monaco Editor** — the code editor engine: [microsoft/monaco-editor](https://github.com/microsoft/monaco-editor)
- The built-in Android terminal runs a user-space Linux environment via `proot` on a real PTY driven by the native Rust core; binaries are shipped inside the APK.

## License

XunCode is licensed under the [Apache License 2.0](LICENSE).
