# Acode Plugin Compatibility (XunCode)

XunCode routes scripts containing `setPluginInit` or `setPluginUnmount` through a headless WebView so they can receive active-file updates. Other scripts try the native runtime first when available. XunCode's native API (`window.xuncode`, `XuncodePlugin.register`, CommonJS `activate/deactivate`) remains the primary API and is unaffected.

## Plugin manifest

Both XunCode (`plugin.json` with `activate/deactivate` exports or `XuncodePlugin.register`) and Acode-style manifests (`id`, `name`, `version`, `main`) are accepted by the installer. When a plugin does not export `activate()`, the shim calls the handler registered with `acode.setPluginInit(pluginId, initFn, settings)`.

## Supported `acode.*` lifecycle

- `acode.setPluginInit(id, initFn, settings)` — `initFn(baseUrl, $page, options)` is called on plugin activation.
  - `baseUrl` — `plugins/<plugin-id>/`.
  - `$page` — dedicated DOM container (hidden until a plugin shows it; helpers `window.__acode_showPage()` / `window.__acode_hidePage()` are available).
  - `options.cacheFile` — lightweight async file-like cache object: `readText/writeText/exists/delete/remove/readJSON/writeJSON`.
  - If `settings.show` or `settings.open` exists, a command named `acode.settings.<id>` is registered in the XunCode command palette.
- `acode.setPluginUnmount(id, unmountFn)` — called on plugin dispose/deactivate.
- `acode.define(name, obj)` / `acode.require(name)`.
- `acode.exec(command, ...args)` — routes to the command bridge.

## Supported `acode.require(...)` modules

| Module | Status |
|---|---|
| `fs`, `fsOperation` | `fsOperation(url)` returns a file-like object with `readFile/readText/writeFile/writeText/appendFile/delete/remove/exists/stat/getMetadata/lsDir/listDir/copy/copyTo/move/moveTo/renameTo/isFile/isDirectory/createFile`; module-level `readFile/writeFile/listDir/createDir/delete/rename/move/copy/stat/exists/...` |
| `editorManager` | `editor` (`getValue/setValue/insert/replace/replaceSelection/getSelection/getSelectedText/clearSelection/getCursorPosition/getCursor/gotoLine/navigateTo/moveCursorTo/scrollToLine/commands/session`), `activeFile` (updated from the active editor tab), `files`, `getFile()`, `addCommand`, `removeCommand`, `on/off/emit` for `switch-file`, `save-file`, `change` and `cursor-change` |
| `commands` | `addCommand/removeCommand`, `add/remove/execute`, `registry` and `acode.addCommand/removeCommand/execCommand/listCommands`. Command objects receive the editor as their first argument. |
| `settings`, `appSettings` | `get/set/update` mapped to plugin settings storage |
| `toast`, `alert`, `confirm`, `prompt`, `select`, `loader` | mapped to XunCode UI prompts/messages |
| `sideButton` | returns `{ show, hide, remove, onClick }`; actions are registered as XunCode commands (visible in the plugin command palette) |
| `contextMenu` | `add(name, items)` registers `onclick`/`action` handlers as XunCode commands |
| `actionStack` | in-memory stack with `push/pop/remove/get/has/clear/list` |
| `notification`, `pushNotification` | mapped to XunCode UI messages |
| `EditorFile` | minimal constructor stub (`path/name/uri/session`, async `write/save/readFile/remove`) |
| `url`, `Url`, `openFolder`, `fileList`, `themes`, `fonts`, `helpers` | basic stubs/aliases |
| `Acode` global alias | `window.Acode === window.acode` (WebView sandbox) |

## Testing

Run `node --test test/acode.test.cjs` from the repository root. The tests execute the JavaScript embedded in the Dart sandbox with a simulated host bridge. They cover asynchronous initialization and cleanup, command registration, file paths and editor events.

## Known limitations

- The WebView is headless. Showing its page does not display a Flutter screen.
- `editorManager.files` currently contains only the active file. `switch-file` receives `null` after the last tab closes. Editor operations that cross the host bridge are asynchronous.
- Ace-specific commands may require changes for CodeMirror or Monaco. The command registry does not install native key bindings.

- Acode's full page/widget framework (jQuery-based UI, sidebar apps, terminal internals, huge `EditorFile` feature set) is not replicated 1:1.
- `$page` is a plain DOM element; plugins that assume a full jQuery object may need a small adapter.
- Complex LSP/formatter integrations and Acode-specific visual chrome are not supported.
- `sideButton` and `contextMenu` actions are exposed through the plugin command palette rather than dedicated native toolbar slots.

## Editor engines

The XunCode editor supports two engines, selectable in Settings → Editor → Engine: **CodeMirror 6** (default, bundled locally for offline use) and **Monaco** (fallback). If CodeMirror fails to initialize, XunCode automatically switches back to Monaco and shows a notice.
