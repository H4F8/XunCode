<p align="center">
  <img src="docs/assets/banner.png" width="100%" alt="XunCode for Android phones and tablets">
</p>

<p align="center">
  <strong>Edit a project, search its files and open a shell on Android.</strong><br>
  XunCode puts file navigation below the editor on a phone and beside it on a tablet.
</p>

<p align="center">
  <a href="https://github.com/H4F8/XunCode/releases/latest"><b>Download APK</b></a>　·　<a href="#quick-start">Quick start</a>　·　<a href="#gallery">Gallery</a>　·　<a href="#settings">Settings</a>　·　<a href="#plugins">Plugins</a>　·　<a href="#build-from-source">Build</a>　·　<a href="https://github.com/H4F8/XunCode-Desktop">Windows</a>
</p>

## Quick start

1. Open [GitHub Releases](https://github.com/H4F8/XunCode/releases/latest) on your device. Download **app-release.apk** under **Assets** and open it to install.
2. Tap **Open file…** to pick a file, or open **Files** to create a project. On a tablet, use the folder icon on the left.
3. Edit a file and tap the save icon. Tap the magnifier below the code to find or replace text in that file. Use **Search** in the navigation bar to look across the project.

> [!NOTE]
> The gallery documents the source tree. The New Year theme and read-only image viewer are local changes. They are not included in the v1.3.2 APK. [Actions builds](https://github.com/H4F8/XunCode/actions/workflows/build.yml) follow the commits on GitHub.

[![Tablet home with recent files beside an expanded project](docs/screenshots/android-tablet.png)](docs/screenshots/android-tablet.png)

## Compatibility

| Component | Support |
| --- | --- |
| Device | Android 8.0 or later (API 26+). The bundled native libraries target ARM64 (`arm64-v8a`). |
| Editor | CodeMirror 6 by default. Monaco is available in settings. Both engines ship in the APK. |
| Terminal | Alpine Linux through PRoot and a Rust pseudo-terminal. No root required. A limited Android shell is available as a fallback. |
| Connectivity | Local editing works offline. Downloads, the marketplace and GitHub sync require a connection. |
| Languages | English and Russian are bundled. Add a `.txt` translation in the Languages folder and refresh the list in settings. |

## Gallery

Select an image to open the full resolution. The app screens below were captured from the Flutter widgets with sample projects and an isolated profile. The editor and terminal examples use the bundled web components, captured separately on a desktop.

<p align="center">
  <a href="docs/screenshots/android-phone.png"><img src="docs/screenshots/android-phone.png" width="28%" alt="Phone home"></a>　<a href="docs/screenshots/android-settings.png"><img src="docs/screenshots/android-settings.png" width="28%" alt="Editor settings"></a>　<a href="docs/screenshots/android-runtimes.png"><img src="docs/screenshots/android-runtimes.png" width="28%" alt="Language installers"></a>
</p>

| [![Read-only preview of the XunCode icon](docs/screenshots/android-image.png)](docs/screenshots/android-image.png) | [![Tablet home with the New Year theme enabled](docs/screenshots/android-winter.png)](docs/screenshots/android-winter.png) |
| :--- | :--- |
| **Images** · Pinch to zoom or double-tap to reset. | **New Year** · Snow stays on the home screen, away from the code. |

<details>
<summary>Compare the two themes on the same tablet layout</summary>

[![Standard and New Year views of the same workspace](docs/comparisons/themes.png)](docs/comparisons/themes.png)

[Standard](docs/screenshots/android-tablet.png) · [New Year](docs/screenshots/android-winter.png)

</details>

## Editing and projects

- **Tabs** keep several files open. A dot marks unsaved changes. With the keyboard open, the extra row gives you brackets, quotes and indentation.
- **Workspace search** lists matching lines and filenames. Turn on case sensitivity to distinguish names such as `User` and `user`.
- **Images** open in read-only tabs. PNG, JPEG, GIF, WebP and BMP previews support panning and zooming.
- **GitHub sync** compares a local project with a repository. Sign in, then open **Settings → Sync → Git repository sync** to review differences before pulling or pushing.
- **Terminal sessions** stay active when you hide the panel. Switch tabs to keep a running command separate from your shell prompt.

## Run an example

Open [habits.mjs](docs/examples/habits.mjs) in the editor. The script calculates progress toward a 14-day goal. With Node.js installed, open **Terminal**, switch to the directory containing the file and run `node habits.mjs`.

| [![Example module in the bundled CodeMirror editor](docs/screenshots/android-code.png)](docs/screenshots/android-code.png) | [![Actual Node.js output displayed by the bundled xterm.js component](docs/screenshots/android-output.png)](docs/screenshots/android-output.png) |
| :--- | :--- |
| **Source** · Change Reading from 12 days to 14. | **Result** · The run shown prints 86%. Save and rerun to see 100%. |

The output shown here came from a desktop Node.js run. The APK does not include Node.js.

## Settings

| Control | What it changes |
| --- | --- |
| Appearance | Choose the app theme, font and size. Switch off snowfall separately or disable the New Year theme. |
| Editor | Select CodeMirror 6 or Monaco, a syntax theme, tab width, line wrapping and auto-save behavior. |
| Completion | Adjust the delay and maximum number of suggestions. |
| [Programming languages](docs/screenshots/android-runtimes.png) | Browse built-in runtimes or add a custom download. Syntax highlighting alone does not install a runtime. |
| Network | Configure an HTTP or SOCKS5 proxy for app requests. |

## Plugins

Browse **Plugins** or install a local folder containing a `plugin.json` manifest and a JavaScript entry file. Open the lightning button below the editor to run registered commands.

> [!WARNING]
> Review a plugin’s source and permissions before installing it. A plugin can request file writes, terminal commands or process execution.

[Plugin API](docs/plugin-api.md) · [Example plugin](example-plugins/hello-world/) · [Acode compatibility](docs/ACODE_COMPAT.md) · [Marketplace backend](market/README.md)

The Acode adapter supports common commands, file operations and editor events. Plugins that require Acode’s own UI, Ace internals or terminal widgets may need changes.

## Build from source

The [Android workflow](.github/workflows/build.yml) uses Linux, Flutter 3.44.8, JDK 17, Node.js 20 and stable Rust. Install Android SDK 36 and NDK 28.2.13676358. Set `ANDROID_SDK_ROOT` to your SDK directory and make sure Cargo, Flutter and Dart are on PATH.

<details>
<summary>Build and test an ARM64 debug APK</summary>

```bash
git clone --recurse-submodules https://github.com/H4F8/XunCode.git
cd XunCode
export ANDROID_NDK_HOME="$ANDROID_SDK_ROOT/ndk/28.2.13676358"
export BINDGEN_EXTRA_CLANG_ARGS_aarch64_linux_android="--sysroot=$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/sysroot"

rustup target add aarch64-linux-android
cargo install cargo-ndk --locked
cargo test --manifest-path mobile_core/Cargo.toml
(cd mobile_core && cargo ndk -t arm64-v8a -o ../android/app/src/main/jniLibs build --release)

npm install
npm run build:editors
./scripts/bundle-rootfs.sh aarch64
flutter pub get
dart run flutter_launcher_icons
flutter analyze --no-fatal-infos
node --test test/acode.test.cjs
flutter test
flutter build apk --debug
```

The APK is written to `build/app/outputs/flutter-apk/app-debug.apk`. Both editor bundles and the Alpine archive are build inputs. If the submodules are missing, run `git submodule update --init --recursive`.

</details>

<details>
<summary>Release signing and update notices</summary>

The tag workflow uses `KEYSTORE_BASE64`, `KEYSTORE_PASSWORD`, `KEY_ALIAS` and `KEY_PASSWORD`. For a local release, keep signing values in the ignored `android/key.properties`. Verify the signing key before distribution. Never publish a debug-signed APK.

Ordinary release notes trigger a soft update notice. For a mandatory GitHub update, use `[HARD UPDATE: GITHUB]` as the first line. Add `RUSTORE` only after that store has approved the build. See the [update service](lib/services/update_service.dart).

</details>

## Troubleshooting

<details>
<summary>Why is my project missing?</summary>

Check the storage paths in settings. The shared project folder is normally `/storage/emulated/0/Shared/XunCode/Projects`. If Android restricts access, the app may use its private directory. Use the folder picker to open an existing project.

</details>

<details>
<summary>Why does the terminal say a command is missing?</summary>

Check whether the session fell back to the Android shell. Alpine tools and installed runtimes may be unavailable there. In Alpine, check the executable with `command -v node` or the equivalent for your runtime.

</details>

<details>
<summary>The editor opens but shows no code</summary>

Switch editor engines in settings and reopen the file. For a local build, check that `npm run build:editors` completed before building the APK.

</details>

## Contributing and license

[Report an issue](https://github.com/H4F8/XunCode/issues) · [Development channel](https://t.me/XunKal1Dev) · [Community](https://t.me/GodPassTGK)

XunCode is licensed under the [Apache License 2.0](LICENSE). The Android app uses Flutter, CodeMirror, Monaco, xterm.js, Alpine Linux and PRoot. The [Rust mobile core](https://github.com/H4F8/xuncode-core) is maintained separately.
