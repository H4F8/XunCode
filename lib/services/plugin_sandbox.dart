import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/plugin.dart';
import '../services/file_service.dart';
import '../services/settings_service.dart';
import 'editor_bridge.dart';
import 'http_client.dart';
import 'plugin_service.dart';
import 'rust_core.dart';
import 'terminal_service.dart';

typedef UiCallback = void Function(String message, {bool isError});
typedef OpenFileCallback = Future<void> Function(String path);
typedef InputBoxCallback = Future<String?> Function(String? title, String? placeholder, String? value);
typedef QuickPickCallback = Future<String?> Function(List<String> items, String? title);

class PluginSandbox {
  final InstalledPlugin plugin;
  EditorBridge editor;
  final UiCallback onUiMessage;
  final OpenFileCallback? onOpenFile;
  final InputBoxCallback? onShowInputBox;
  final QuickPickCallback? onShowQuickPick;

  HeadlessInAppWebView? _headless;
  InAppWebViewController? _ctrl;
  final _registeredCommands = <String>{};
  final _ready = Completer<void>();
  bool _nativeMode = false;
  bool _disposed = false;
  String? _nativeError;

  PluginSandbox({
    required this.plugin,
    required this.editor,
    required this.onUiMessage,
    this.onOpenFile,
    this.onShowInputBox,
    this.onShowQuickPick,
  });

  Future<void> load({Map<String, String>? initialFile}) async {
    final code = await PluginService.readPluginCode(plugin);
    // Only the WebView receives active-file notifications.
    final acodePlugin = RegExp(r'\bsetPlugin(?:Init|Unmount)\b').hasMatch(code);
    if (!acodePlugin && RustCore.isAvailable) {
      try {
        await RustCore.pluginLoad(plugin.id, code);
        _nativeMode = true;
        _nativeError = null;
        unawaited(_pumpLoop());
        // Give the runtime a moment to load/register commands / report error.
        final deadline = DateTime.now().add(const Duration(milliseconds: 3000));
        while (DateTime.now().isBefore(deadline)) {
          if (_nativeError != null) throw Exception(_nativeError);
          if (_registeredCommands.isNotEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        if (_nativeError != null) throw Exception(_nativeError);
        if (!_ready.isCompleted) _ready.complete();
        return _ready.future;
      } catch (_) {
        _nativeMode = false;
        _nativeError = null;
        try { await RustCore.pluginDispose(plugin.id); } catch (_) {}
        // Fall back to WebView sandbox below.
      }
    }
    final html = _bootstrapHtml(plugin.id, code, initialFile);
    _headless = HeadlessInAppWebView(
      initialData: InAppWebViewInitialData(
        data: html,
        mimeType: 'text/html',
        encoding: 'utf-8',
        baseUrl: WebUri('about:blank'),
      ),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        transparentBackground: true,
        allowFileAccessFromFileURLs: false,
        allowUniversalAccessFromFileURLs: false,
      ),
      onWebViewCreated: (c) {
        _ctrl = c;
        _registerHostHandlers(c);
      },
      onLoadStop: (controller, _) async {
        if (_ready.isCompleted) return;
        try {
          final result = await controller.callAsyncJavaScript(
            functionBody: '''
              if (typeof window.__startPlugin !== 'function') {
                throw new Error('Plugin script did not load');
              }
              await window.__startPlugin();
            ''',
          ).timeout(const Duration(seconds: 15));
          if (result?.error != null) throw StateError(result!.error.toString());
          if (!_ready.isCompleted) _ready.complete();
        } catch (error, stack) {
          if (!_ready.isCompleted) _ready.completeError(error, stack);
        }
      },
    );
    await _headless!.run();
    return _ready.future;
  }

  Future<void> dispose() async {
    _disposed = true;
    if (_nativeMode) {
      try {
        await RustCore.pluginDispose(plugin.id);
      } catch (_) {}
      return;
    }
    try {
      await _ctrl?.callAsyncJavaScript(
        functionBody: 'await window.__plugin_deactivate?.();',
      ).timeout(const Duration(seconds: 3));
    } catch (_) {}
    try {
      await _headless?.dispose();
    } catch (_) {}
    _headless = null;
    _ctrl = null;
  }

  Future<void> executeCommand(String id) async {
    if (!_registeredCommands.contains(id)) return;
    if (_nativeMode) {
      try {
        await RustCore.pluginRunCommand(plugin.id, id);
      } catch (e) {
        onUiMessage('Plugin command failed ($id): $e', isError: true);
      }
      return;
    }
    try {
      await _ctrl?.evaluateJavascript(
        source: 'window.__plugin_run_command && window.__plugin_run_command(${jsonEncode(id)})',
      );
    } catch (e) {
      onUiMessage('Plugin command failed ($id): $e', isError: true);
    }
  }

  Set<String> get commands => Set.unmodifiable(_registeredCommands);

  void _registerHostHandlers(InAppWebViewController c) {
    c.addJavaScriptHandler(
      handlerName: 'host.invoke',
      callback: (args) async {
        if (args.isEmpty) return {'ok': false, 'error': 'no args'};
        final method = args[0]?.toString() ?? '';
        final params = args.length > 1 && args[1] is Map
            ? Map<String, dynamic>.from(args[1] as Map)
            : <String, dynamic>{};
        try {
          final result = await _dispatch(method, params);
          return {'ok': true, 'value': result};
        } catch (e) {
          return {'ok': false, 'error': e.toString()};
        }
      },
    );
    c.addJavaScriptHandler(
      handlerName: 'host.registerCommand',
      callback: (args) {
        if (args.isEmpty) return null;
        final id = args[0]?.toString() ?? '';
        if (id.isNotEmpty) _registeredCommands.add(id);
        return null;
      },
    );
    c.addJavaScriptHandler(
      handlerName: 'host.unregisterCommand',
      callback: (args) {
        if (args.isNotEmpty) _registeredCommands.remove(args.first?.toString());
        return null;
      },
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Permission map: which methods require which permission
  // ─────────────────────────────────────────────────────────────────────────
  static const _permMap = <String, String>{
    // fs write
    'fs.writeFile': 'fs.write', 'fs.appendFile': 'fs.write',
    'fs.deleteFile': 'fs.write', 'fs.deleteDir': 'fs.write',
    'fs.createDir': 'fs.write', 'fs.copy': 'fs.write',
    'fs.move': 'fs.write', 'fs.delete': 'fs.write',
    // terminal
    'terminal.run': 'terminal', 'terminal.create': 'terminal',
    'terminal.send': 'terminal', 'terminal.kill': 'terminal',
    // process
    'process.spawn': 'process', 'process.exec': 'process',
    // settings write
    'settings.set': 'settings.write',
    // storage write
    'storage.set': 'storage.write', 'storage.delete': 'storage.write',
    'storage.clear': 'storage.write', 'storage.setBinary': 'storage.write',
  };

  Future<void> _checkPermission(String method) async {
    final required = _permMap[method];
    if (required == null) return; // no permission needed
    final granted = await PluginService.getGrantedPermissions(plugin.id);
    if (!granted.contains(required)) {
      // Auto-grant for plugins that declare it in plugin.json
      if (plugin.permissions.contains(required)) {
        await PluginService.grantPermission(plugin.id, required);
        return;
      }
      throw Exception('Permission denied: $required (request it in plugin.json permissions[])');
    }
  }

  void _syncNativeCommands(Map<String, dynamic> ev) {
    final cmds = ev['commands'];
    if (cmds is List) {
      _registeredCommands
        ..clear()
        ..addAll(cmds.map((e) => e.toString()).where((e) => e.isNotEmpty));
    }
  }

  Future<void> _handleNativeHostCall(Map<String, dynamic> ev) async {
    final callId = (ev['callId'] as num?)?.toInt() ?? 0;
    final method = ev['method']?.toString() ?? '';
    final params = ev['params'] is Map
        ? Map<String, dynamic>.from(ev['params'] as Map)
        : <String, dynamic>{};
    try {
      final value = await _dispatch(method, params);
      await RustCore.pluginRespond(
        pluginId: plugin.id,
        callId: callId,
        ok: true,
        value: value,
      );
    } catch (e) {
      await RustCore.pluginRespond(
        pluginId: plugin.id,
        callId: callId,
        ok: false,
        error: e.toString(),
      );
    }
  }

  Future<void> _pumpLoop() async {
    while (!_disposed && _nativeMode) {
      try {
        final ev = await RustCore.pluginPoll(plugin.id);
        _syncNativeCommands(ev);
        final state = ev['state']?.toString();
        if (state == 'host_call') {
          await _handleNativeHostCall(ev);
          continue;
        }
        if (state == 'error' || state == 'dead') {
          _nativeError = ev['error']?.toString() ?? 'native plugin error';
          onUiMessage('Plugin : ', isError: true);
          return;
        }
      } catch (e) {
        // Keep loop alive; transient bridge errors shouldn't kill UI.
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Dispatch — маршрутизация вызовов JS → Dart
  // ─────────────────────────────────────────────────────────────────────────
  Future<dynamic> _dispatch(String method, Map<String, dynamic> p) async {
    await _checkPermission(method);
    switch (method) {
      // ── editor ──────────────────────────────────────────────────────
      case 'editor.getText':
        return editor.getText();
      case 'editor.setText':
        await editor.setText(p['text']?.toString() ?? '');
        return null;
      case 'editor.getSelection':
        return editor.getSelection();
      case 'editor.setSelection':
        await editor.setSelection(
          (p['startLine'] as num?)?.toInt() ?? 1,
          (p['startColumn'] as num?)?.toInt() ?? 1,
          (p['endLine'] as num?)?.toInt() ?? 1,
          (p['endColumn'] as num?)?.toInt() ?? 1,
        );
        return null;
      case 'editor.insertText':
        await editor.insertText(p['text']?.toString() ?? '');
        return null;
      case 'editor.replaceRange':
        await editor.replaceRange(
          (p['startLine'] as num?)?.toInt() ?? 1,
          (p['startColumn'] as num?)?.toInt() ?? 1,
          (p['endLine'] as num?)?.toInt() ?? 1,
          (p['endColumn'] as num?)?.toInt() ?? 1,
          p['text']?.toString() ?? '',
        );
        return null;
      case 'editor.getLine':
        return editor.getLine((p['line'] as num?)?.toInt() ?? 1);
      case 'editor.getLines':
        return editor.getLines();
      case 'editor.getLanguage':
        return editor.getLanguage();
      case 'editor.setLanguage':
        await editor.setLanguage(p['language']?.toString() ?? 'plaintext');
        return null;
      case 'editor.formatDocument':
        await editor.formatDocument();
        return null;
      case 'editor.getCursorPosition':
        return editor.getCursorPosition();
      case 'editor.setCursorPosition':
        await editor.setCursorPosition(
          (p['line'] as num?)?.toInt() ?? 1,
          (p['column'] as num?)?.toInt() ?? 1,
        );
        return null;
      case 'editor.executeCommand':
        await editor.executeCommand(p['command']?.toString() ?? '');
        return null;
      case 'editor.openFile':
        if (onOpenFile != null) await onOpenFile!(p['path']?.toString() ?? '');
        return null;
      case 'editor.getOpenFiles':
        return <String>[]; // TODO: track open files
      case 'editor.closeFile':
        return null; // TODO

      // ── ui ──────────────────────────────────────────────────────────
      case 'ui.showMessage':
        onUiMessage(p['text']?.toString() ?? '');
        return null;
      case 'ui.showError':
        onUiMessage(p['text']?.toString() ?? '', isError: true);
        return null;
      case 'ui.showWarning':
        onUiMessage('⚠ ${p['text']?.toString() ?? ''}');
        return null;
      case 'ui.showInputBox':
        return onShowInputBox?.call(
          p['title']?.toString(),
          p['placeholder']?.toString(),
          p['value']?.toString(),
        );
      case 'ui.showQuickPick':
        final items = (p['items'] is List)
            ? (p['items'] as List).map((e) => e.toString()).toList()
            : <String>[];
        return onShowQuickPick?.call(items, p['title']?.toString());
      case 'ui.showProgress':
        // fire-and-forget: plugin manages its own progress UI via messages
        return null;
      case 'ui.createStatusBarItem':
        return {'setText': () {}, 'dispose': () {}};
      case 'ui.createWebViewPanel':
        return {'postMessage': () {}, 'dispose': () {}};
      case 'ui.showDiff':
        return {'accepted': false}; // plugin shows diff via its own UI
      case 'ui.withProgress':
        await (p['task'] as Future?)?.catchError((_) {});
        return null;

      // ── storage ─────────────────────────────────────────────────────
      case 'storage.get':
        return _storageGet(p['key']?.toString() ?? '');
      case 'storage.set':
        await _storageSet(p['key']?.toString() ?? '', p['value']?.toString() ?? '');
        return null;
      case 'storage.delete':
        await _storageDelete(p['key']?.toString() ?? '');
        return null;
      case 'storage.clear':
        await _storageClear();
        return null;
      case 'storage.getBinary':
        return _storageGetBinary(p['key']?.toString() ?? '');
      case 'storage.setBinary':
        await _storageSetBinary(
          p['key']?.toString() ?? '',
          p['data'] is List<int> ? p['data'] as List<int> : [],
        );
        return null;

      // ── http ────────────────────────────────────────────────────────
      case 'http.get':
        return _httpGet(p);
      case 'http.post':
        return _httpPost(p);
      case 'http.put':
        return _httpPut(p);
      case 'http.patch':
        return _httpPatch(p);
      case 'http.delete':
        return _httpDelete(p);
      case 'http.stream':
        return _httpStream(p);
      case 'http.webSocket':
        return {'id': ''}; // WS handled differently, placeholder

      // ── fs ──────────────────────────────────────────────────────────
      case 'fs.readFile':
        return _fsReadFile(p['path']?.toString() ?? '');
      case 'fs.writeFile':
        return _fsWriteFile(p['path']?.toString() ?? '', p['data']?.toString() ?? '');
      case 'fs.deleteFile':
        return _fsDeleteFile(p['path']?.toString() ?? '');
      case 'fs.delete':
        return _fsDelete(p['path']?.toString() ?? '');
      case 'fs.createDir':
        return _fsCreateDir(p['path']?.toString() ?? '');
      case 'fs.deleteDir':
        return _fsDeleteDir(p['path']?.toString() ?? '');
      case 'fs.exists':
        return _fsExists(p['path']?.toString() ?? '');
      case 'fs.listDir':
        return _fsListDir(p['path']?.toString() ?? '');
      case 'fs.copy':
        return _fsCopy(p['from']?.toString() ?? '', p['to']?.toString() ?? '');
      case 'fs.move':
        return _fsMove(p['from']?.toString() ?? '', p['to']?.toString() ?? '');
      case 'fs.watch':
        return {'dispose': () {}};
      case 'fs.getRoot':
        await FileService.ensureLayout();
        return FileService.projectsDir;
      case 'fs.getCurrent':
        return FileService.projectsDir;
      case 'fs.stat':
        return _fsStat(p['path']?.toString() ?? '');
      case 'fs.appendFile':
        return _fsAppendFile(p['path']?.toString() ?? '', p['data']?.toString() ?? '');
      case 'fs.readDir':
        return _fsListDir(p['path']?.toString() ?? '');

      // ── workspace ───────────────────────────────────────────────────
      case 'workspace.getRoot':
        await FileService.ensureLayout();
        return FileService.projectsDir;
      case 'workspace.findFiles':
        return _workspaceFindFiles(p['pattern']?.toString() ?? '');
      case 'workspace.openFile':
        if (onOpenFile != null) await onOpenFile!(p['path']?.toString() ?? '');
        return null;
      case 'workspace.getOpenFiles':
        return <String>[];

      // ── terminal ────────────────────────────────────────────────────
      case 'terminal.run':
        return _terminalRun(p['cmd']?.toString() ?? '', p['cwd']?.toString());
      case 'terminal.create':
        return TerminalBridge.create(id: 'plugin-${plugin.id}', cols: 80, rows: 24)
            .then((_) => 'plugin-${plugin.id}');
      case 'terminal.send':
        TerminalBridge.write(id: 'plugin-${plugin.id}', data: p['input']?.toString() ?? '');
        return null;
      case 'terminal.kill':
        await TerminalBridge.kill(id: 'plugin-${plugin.id}');
        return null;
      case 'terminal.onOutput':
        // Plugin subscribes via hook, returns dispose fn
        return {'dispose': () {}};

      // ── process ─────────────────────────────────────────────────────
      case 'process.spawn':
        return _processSpawn(p['cmd']?.toString() ?? '', p['args'], p['cwd']?.toString(), p['env']);
      case 'process.exec':
        return _processExec(p['cmd']?.toString() ?? '', p['cwd']?.toString());

      // ── settings ────────────────────────────────────────────────────
      case 'settings.get':
        return _settingsGet(p['key']?.toString() ?? '');
      case 'settings.set':
        await _settingsSet(p['key']?.toString() ?? '', p['value']);
        return null;
      case 'settings.getAll':
        return _settingsGetAll();
      case 'settings.onDidChange':
        return {'dispose': () {}};

      // plugins/libs
      case 'plugins.requireLib':
        final id = p['id']?.toString() ?? '';
        final lib = await PluginService.readPluginCodeById(id);
        if (lib == null) throw Exception('Library plugin not installed: $id');
        return lib;

      default:
        throw Exception('Unknown method: $method');
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // FS helpers
  // ─────────────────────────────────────────────────────────────────────────
  Future<T> _preferRust<T>(
    Future<T> Function() native,
    Future<T> Function() fallback,
  ) async {
    if (RustCore.isAvailable) {
      try {
        return await native();
      } catch (_) {}
    }
    return fallback();
  }

  Future<String?> _fsReadFile(String path) {
    return _preferRust<String?>(
      () => RustCore.readFile(path),
      () async {
        final f = File(path);
        if (!await f.exists()) return null;
        return f.readAsString();
      },
    );
  }

  Future<void> _fsWriteFile(String path, String data) {
    return _preferRust<void>(
      () => RustCore.writeFile(path, data),
      () async {
        final f = File(path);
        await f.parent.create(recursive: true);
        await f.writeAsString(data);
      },
    );
  }

  Future<void> _fsAppendFile(String path, String data) {
    return _preferRust<void>(
      () => RustCore.writeFile(path, data, append: true),
      () async {
        final f = File(path);
        await f.parent.create(recursive: true);
        await f.writeAsString(data, mode: FileMode.append);
      },
    );
  }

  Future<bool> _fsDelete(String path) {
    return _preferRust<bool>(
      () => RustCore.delete(path, recursive: true),
      () async {
        final type = await FileSystemEntity.type(path);
        if (type == FileSystemEntityType.notFound) return false;
        if (type == FileSystemEntityType.directory) {
          await Directory(path).delete(recursive: true);
        } else {
          await File(path).delete();
        }
        return true;
      },
    );
  }

  Future<bool> _fsDeleteFile(String path) {
    return _preferRust<bool>(
      () => RustCore.deleteFile(path),
      () async {
        final f = File(path);
        if (!await f.exists()) return false;
        await f.delete();
        return true;
      },
    );
  }

  Future<void> _fsCreateDir(String path) {
    return _preferRust<void>(
      () async {
        await RustCore.createDir(path);
      },
      () async {
        await Directory(path).create(recursive: true);
      },
    );
  }

  Future<bool> _fsDeleteDir(String path) {
    return _preferRust<bool>(
      () => RustCore.deleteDir(path),
      () async {
        final d = Directory(path);
        if (!await d.exists()) return false;
        await d.delete(recursive: true);
        return true;
      },
    );
  }

  Future<bool> _fsExists(String path) {
    return _preferRust<bool>(
      () => RustCore.exists(path),
      () async {
        if (await File(path).exists()) return true;
        if (await Directory(path).exists()) return true;
        return false;
      },
    );
  }

  Future<List<Map<String, Object>>> _fsListDir(String path) {
    return _preferRust<List<Map<String, Object>>>(
      () => RustCore.listDir(path),
      () async {
        final dir = Directory(path);
        if (!await dir.exists()) return [];
        final out = <Map<String, Object>>[];
        await for (final entity in dir.list(followLinks: false)) {
          out.add({
            'name': entity.path.split('/').last,
            'path': entity.path,
            'isDir': entity is Directory,
          });
        }
        return out;
      },
    );
  }

  Future<void> _fsCopy(String from, String to) {
    return _preferRust<void>(
      () async {
        await RustCore.copy(from, to);
      },
      () async {
        final src = File(from);
        if (await src.exists()) {
          await Directory(to).parent.create(recursive: true);
          await src.copy(to);
        } else {
          // Copy directory recursively
          final srcDir = Directory(from);
          if (!await srcDir.exists()) return;
          await for (final entity in srcDir.list(recursive: true)) {
            final rel = entity.path.substring(srcDir.path.length + 1);
            final dstPath = '$to/$rel';
            if (entity is Directory) {
              await Directory(dstPath).create(recursive: true);
            } else if (entity is File) {
              await Directory(dstPath).parent.create(recursive: true);
              await File(entity.path).copy(dstPath);
            }
          }
        }
      },
    );
  }

  Future<void> _fsMove(String from, String to) {
    return _preferRust<void>(
      () async {
        await RustCore.move(from, to);
      },
      () async {
        final type = await FileSystemEntity.type(from);
        if (type == FileSystemEntityType.file) {
          await File(from).rename(to);
        } else if (type == FileSystemEntityType.directory) {
          await Directory(from).rename(to);
        }
      },
    );
  }

  Future<Map<String, Object>?> _fsStat(String path) {
    return _preferRust<Map<String, Object>?>(
      () => RustCore.stat(path),
      () async {
        final stat = await FileStat.stat(path);
        if (stat.type == FileSystemEntityType.notFound) return null;
        return {
          'size': stat.size,
          'modified': stat.modified.toIso8601String(),
          'created': stat.changed.toIso8601String(),
          'isFile': stat.type == FileSystemEntityType.file,
          'isDir': stat.type == FileSystemEntityType.directory,
        };
      },
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Workspace helpers
  // ─────────────────────────────────────────────────────────────────────────
  Future<List<String>> _workspaceFindFiles(String pattern) async {
    await FileService.ensureLayout();
    final root = Directory(FileService.projectsDir);
    final results = <String>[];
    final regex = _globToRegExp(pattern);
    if (!await root.exists()) return results;
    if (RustCore.isAvailable) {
      try {
        return await RustCore.findFiles(root.path, pattern, limit: 1000);
      } catch (_) {}
    }
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel = entity.path.substring(root.path.length + 1);
      if (regex.hasMatch(rel)) results.add(entity.path);
      if (results.length >= 1000) break;
    }
    return results;
  }

  static RegExp _globToRegExp(String pattern) {
    if (pattern.isEmpty) return RegExp(r'.*');
    final sb = StringBuffer('^');
    var i = 0;
    while (i < pattern.length) {
      final c = pattern[i];
      if (c == '*') {
        if (i + 1 < pattern.length && pattern[i + 1] == '*') {
          sb.write('.*');
          i += 2;
          continue;
        }
        sb.write('[^/]*');
      } else if (c == '?') {
        sb.write('[^/]');
      } else if ('.+()[]{}^\$\\|'.contains(c)) {
        sb.write('\\$c');
      } else {
        sb.write(c);
      }
      i++;
    }
    sb.write(r'$');
    return RegExp(sb.toString());
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Storage helpers (namespaced)
  // ─────────────────────────────────────────────────────────────────────────
  String get _prefix => 'plugin:${plugin.id}:';

  Future<String?> _storageGet(String key) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('$_prefix$key');
  }

  Future<void> _storageSet(String key, String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_prefix$key', value);
  }

  Future<void> _storageDelete(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_prefix$key');
  }

  Future<void> _storageClear() async {
    final prefs = await SharedPreferences.getInstance();
    for (final k in prefs.getKeys().where((k) => k.startsWith(_prefix))) {
      await prefs.remove(k);
    }
  }

  Future<Uint8List?> _storageGetBinary(String key) async {
    final prefs = await SharedPreferences.getInstance();
    final b64 = prefs.getString('$_prefix$key');
    if (b64 == null) return null;
    return base64Decode(b64);
  }

  Future<void> _storageSetBinary(String key, List<int> data) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_prefix$key', base64Encode(data));
  }

  // ─────────────────────────────────────────────────────────────────────────
  // HTTP helpers
  // ─────────────────────────────────────────────────────────────────────────
  Map<String, String> _parseHeaders(dynamic headers) {
    if (headers is! Map) return <String, String>{};
    return headers.map((k, v) => MapEntry(k.toString(), v.toString()));
  }

  Future<Map<String, dynamic>> _httpGet(Map<String, dynamic> p) async {
    final url = p['url']?.toString() ?? '';
    final client = AppHttp.client();
    try {
      final res = await client.get(Uri.parse(url), headers: _parseHeaders(p['headers']))
          .timeout(Duration(seconds: (p['timeout'] as num?)?.toInt() ?? 30));
      return {'status': res.statusCode, 'body': res.body, 'headers': res.headers};
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> _httpPost(Map<String, dynamic> p) async {
    final url = p['url']?.toString() ?? '';
    final body = p['body'];
    final encoded = body is String ? body : jsonEncode(body);
    final client = AppHttp.client();
    try {
      final res = await client.post(Uri.parse(url), headers: _parseHeaders(p['headers']), body: encoded)
          .timeout(Duration(seconds: (p['timeout'] as num?)?.toInt() ?? 30));
      return {'status': res.statusCode, 'body': res.body, 'headers': res.headers};
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> _httpPut(Map<String, dynamic> p) async {
    final url = p['url']?.toString() ?? '';
    final body = p['body'];
    final encoded = body is String ? body : jsonEncode(body);
    final client = AppHttp.client();
    try {
      final res = await client.put(Uri.parse(url), headers: _parseHeaders(p['headers']), body: encoded)
          .timeout(Duration(seconds: (p['timeout'] as num?)?.toInt() ?? 30));
      return {'status': res.statusCode, 'body': res.body, 'headers': res.headers};
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> _httpPatch(Map<String, dynamic> p) async {
    final url = p['url']?.toString() ?? '';
    final body = p['body'];
    final encoded = body is String ? body : jsonEncode(body);
    final client = AppHttp.client();
    try {
      final res = await client.patch(Uri.parse(url), headers: _parseHeaders(p['headers']), body: encoded)
          .timeout(Duration(seconds: (p['timeout'] as num?)?.toInt() ?? 30));
      return {'status': res.statusCode, 'body': res.body, 'headers': res.headers};
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> _httpDelete(Map<String, dynamic> p) async {
    final url = p['url']?.toString() ?? '';
    final client = AppHttp.client();
    try {
      final res = await client.delete(Uri.parse(url), headers: _parseHeaders(p['headers']))
          .timeout(Duration(seconds: (p['timeout'] as num?)?.toInt() ?? 30));
      return {'status': res.statusCode, 'body': res.body, 'headers': res.headers};
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> _httpStream(Map<String, dynamic> p) async {
    final url = p['url']?.toString() ?? '';
    final headers = _parseHeaders(p['headers']);
    final req = http.Request('GET', Uri.parse(url));
    req.headers.addAll(headers);
    final client = AppHttp.client();
    try {
      final streamed = await client.send(req).timeout(
        Duration(seconds: (p['timeout'] as num?)?.toInt() ?? 60),
      );
      final chunks = <int>[];
      await for (final chunk in streamed.stream) {
        chunks.addAll(chunk);
        // onChunk callback could be invoked here if we had a mechanism
      }
      final body = utf8.decode(chunks);
      return {'status': streamed.statusCode, 'body': body};
    } finally {
      client.close();
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Terminal / Process helpers
  // ─────────────────────────────────────────────────────────────────────────
  Future<Map<String, dynamic>> _terminalRun(String cmd, String? cwd) async {
    try {
      final result = await Process.run(
        'sh',
        ['-c', cmd],
        workingDirectory: cwd,
        runInShell: false,
      ).timeout(const Duration(minutes: 5));
      return {
        'stdout': result.stdout.toString(),
        'stderr': result.stderr.toString(),
        'exitCode': result.exitCode,
      };
    } catch (e) {
      return {'stdout': '', 'stderr': e.toString(), 'exitCode': -1};
    }
  }

  Future<Map<String, dynamic>> _processSpawn(String cmd, dynamic args, String? cwd, dynamic env) async {
    final argList = (args is List) ? args.map((e) => e.toString()).toList() : <String>[];
    try {
      final result = await Process.run(
        cmd,
        argList,
        workingDirectory: cwd,
        environment: env is Map ? env.map((k, v) => MapEntry(k.toString(), v.toString())) : null,
        runInShell: true,
      ).timeout(const Duration(minutes: 10));
      return {
        'stdout': result.stdout.toString(),
        'stderr': result.stderr.toString(),
        'exitCode': result.exitCode,
      };
    } catch (e) {
      return {'stdout': '', 'stderr': e.toString(), 'exitCode': -1};
    }
  }

  Future<Map<String, dynamic>> _processExec(String cmd, String? cwd) async {
    return _terminalRun(cmd, cwd);
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Settings helpers
  // ─────────────────────────────────────────────────────────────────────────
  dynamic _settingsGet(String key) {
    final s = SettingsService.instance;
    switch (key) {
      case 'theme': return s.themeMode == ThemeMode.light ? 'light' : 'dark';
      case 'fontSize': return s.fontSize;
      case 'fontFamily': return s.fontFamily;
      case 'tabSize': return s.tabSize;
      case 'wordWrap': return s.wordWrap;
      case 'autoSave': return s.autoSave;
      case 'developerMode': return s.developerMode;
      case 'language': return s.language;
      case 'completionEnabled': return s.completionEnabled;
      case 'completionDelayMs': return s.completionDelayMs;
      case 'completionMaxItems': return s.completionMaxItems;
      default: return null;
    }
  }

  Future<void> _settingsSet(String key, dynamic value) async {
    // Currently settings changes are best-effort; full persistence requires
    // wiring each key to SharedPreferences. For now we silently accept.
  }

  Map<String, dynamic> _settingsGetAll() {
    return {
      'theme': SettingsService.instance.themeMode == ThemeMode.light ? 'light' : 'dark',
      'fontSize': SettingsService.instance.fontSize,
      'fontFamily': SettingsService.instance.fontFamily,
      'tabSize': SettingsService.instance.tabSize,
      'wordWrap': SettingsService.instance.wordWrap,
      'autoSave': SettingsService.instance.autoSave,
      'developerMode': SettingsService.instance.developerMode,
      'language': SettingsService.instance.language,
      'completionEnabled': SettingsService.instance.completionEnabled,
      'completionDelayMs': SettingsService.instance.completionDelayMs,
      'completionMaxItems': SettingsService.instance.completionMaxItems,
    };
  }

  // ─────────────────────────────────────────────────────────────────────────
  // JS bootstrap, hook firing, public helpers
  // ─────────────────────────────────────────────────────────────────────────
  Future<void> fireHook(String name, [Object? data]) async {
    if (_nativeMode) {
      try {
        await RustCore.pluginFireHook(plugin.id, name, data);
      } catch (_) {}
      return;
    }
    await _ctrl?.evaluateJavascript(
      source:
          'window.__plugin_fire_hook && window.__plugin_fire_hook(${jsonEncode(name)}, ${jsonEncode(data)})',
    );
  }

  Future<void> notifyActiveFile({required String name, required String path, required String language}) async {
    if (_nativeMode) return;
    if (_ctrl == null) return;
    final payload = jsonEncode({'name': name, 'path': path, 'uri': path, 'language': language});
    try {
      await _ctrl!.evaluateJavascript(source: 'window.__xuncode_setActiveFile && window.__xuncode_setActiveFile($payload);');
    } catch (_) {}
  }

  String _bootstrapHtml(String pluginId, String code, Map<String, String>? initialFile) {
    final initialJson = jsonEncode(initialFile).replaceAll('<', r'\u003c');
    final pluginJson = jsonEncode(pluginId).replaceAll('<', r'\u003c');
    const runtime = r'''
      (function () {
        const pending = new Map();
        let nextId = 1;

        function invoke(method, params) {
          return window.flutter_inappwebview.callHandler('host.invoke', method, params || {})
            .then(r => {
              if (!r) return null;
              if (r.ok === false) throw new Error(r.error || 'invoke failed');
              return r.value;
            });
        }

        const commands = new Map();
        const hooks = {};

        function on(name, cb) {
          (hooks[name] = hooks[name] || []).push(cb);
        }

        function __reportPluginError(e, where) {
          try {
            const msg = (e && (e.stack || e.message)) ? String(e.stack || e.message) : String(e);
            console.error('[xunplugin]', where, msg);
            return invoke('ui.showError', { text: 'Plugin error: ' + msg }).catch(() => {});
          } catch (_) {}
        }

        window.__plugin_fire_hook = function (name, data) {
          (hooks[name] || []).forEach(cb => {
            try { Promise.resolve(cb(data)).catch(e => __reportPluginError(e, 'hook:' + String(name))); }
            catch (e) { __reportPluginError(e, 'hook:' + String(name)); }
          });
        };

        window.__plugin_run_command = function (id) {
          const cb = commands.get(id);
          if (!cb) return;
          try { Promise.resolve(cb()).catch(e => __reportPluginError(e, 'command:' + String(id))); }
          catch (e) { __reportPluginError(e, 'command:' + String(id)); }
        };

        // ── editor ──────────────────────────────────────────────────────
        const editor = {
          getText: () => invoke('editor.getText'),
          setText: (t) => invoke('editor.setText', { text: String(t) }),
          getSelection: () => invoke('editor.getSelection'),
          setSelection: (sl, sc, el, ec) => invoke('editor.setSelection',
            { startLine: sl, startColumn: sc, endLine: el, endColumn: ec }),
          insertText: (t) => invoke('editor.insertText', { text: String(t) }),
          replaceRange: (sl, sc, el, ec, t) => invoke('editor.replaceRange',
            { startLine: sl, startColumn: sc, endLine: el, endColumn: ec, text: String(t) }),
          getLine: (l) => invoke('editor.getLine', { line: l }),
          getLines: () => invoke('editor.getLines'),
          getLanguage: () => invoke('editor.getLanguage'),
          setLanguage: (id) => invoke('editor.setLanguage', { language: String(id) }),
          formatDocument: () => invoke('editor.formatDocument'),
          getCursorPosition: () => invoke('editor.getCursorPosition'),
          setCursorPosition: (l, c) => invoke('editor.setCursorPosition', { line: l, column: c }),
          executeCommand: (cmd) => invoke('editor.executeCommand', { command: String(cmd) }),
          openFile: (path) => invoke('editor.openFile', { path: String(path) }),
          getOpenFiles: () => invoke('editor.getOpenFiles'),
          closeFile: (path) => invoke('editor.closeFile', { path: String(path) }),
          getValue: () => invoke('editor.getText'),
          setValue: (v) => invoke('editor.setText', { text: String(v) }),
          getCursor: () => invoke('editor.getCursorPosition'),
          setCursor: (line, col) => invoke('editor.setCursorPosition', { line: line, column: col }),
        };

        // ── ui ──────────────────────────────────────────────────────────
        const ui = {
          showMessage: (text) => invoke('ui.showMessage', { text: String(text) }),
          showError: (text) => invoke('ui.showError', { text: String(text) }),
          showWarning: (text) => invoke('ui.showWarning', { text: String(text) }),
          showInputBox: (opts) => invoke('ui.showInputBox', {
            title: opts && opts.title ? String(opts.title) : null,
            placeholder: opts && opts.placeholder ? String(opts.placeholder) : null,
            value: opts && opts.value ? String(opts.value) : null,
          }),
          showQuickPick: (items, opts) => invoke('ui.showQuickPick', {
            items: Array.isArray(items) ? items.map(String) : [],
            title: opts && opts.title ? String(opts.title) : null,
          }),
          showProgress: (title) => invoke('ui.showProgress', { title: String(title) }),
          showDiff: (opts) => invoke('ui.showDiff', {
            original: opts && opts.original ? String(opts.original) : '',
            modified: opts && opts.modified ? String(opts.modified) : '',
          }),
          withProgress: (opts, task) => invoke('ui.withProgress', {
            title: opts && opts.title ? String(opts.title) : '',
          }),
          addStatusBarItem: (_item) => ({ dispose: () => {} }),
          registerStatusBarItem: (_item) => ({ dispose: () => {} }),
          createStatusBarItem: () => ({ setText: () => {}, dispose: () => {} }),
          createWebViewPanel: (opts) => ({
            html: opts && opts.html ? String(opts.html) : '',
            setTitle: () => {},
            postMessage: () => {},
            onMessage: (cb) => ({ dispose: () => {} }),
            update: (h) => {},
            close: () => {},
            dispose: () => {},
          }),
          createPanel: (opts) => ({
            html: opts && opts.html ? String(opts.html) : '',
            setTitle: (t) => {},
            postMessage: (m) => {},
            onMessage: (cb) => ({ dispose: () => {} }),
            update: (h) => {},
            close: () => {},
            dispose: () => {},
          }),
        };

        // ── storage ─────────────────────────────────────────────────────
        const storage = {
          get: (k) => invoke('storage.get', { key: String(k) }),
          set: (k, v) => invoke('storage.set', { key: String(k), value: String(v) }),
          delete: (k) => invoke('storage.delete', { key: String(k) }),
          clear: () => invoke('storage.clear'),
          getBinary: (k) => invoke('storage.getBinary', { key: String(k) }),
          setBinary: (k, data) => invoke('storage.setBinary', { key: String(k), data: data || [] }),
        };

        // ── http ────────────────────────────────────────────────────────
        const http = {
          get: (url, headers) => invoke('http.get', { url: String(url), headers: headers || {} }),
          post: (url, body, headers) => invoke('http.post',
            { url: String(url), body: body, headers: headers || {} }),
          put: (url, body, headers) => invoke('http.put',
            { url: String(url), body: body, headers: headers || {} }),
          patch: (url, body, headers) => invoke('http.patch',
            { url: String(url), body: body, headers: headers || {} }),
          delete: (url, headers) => invoke('http.delete',
            { url: String(url), headers: headers || {} }),
          stream: (url, opts) => invoke('http.stream',
            { url: String(url), headers: (opts && opts.headers) || {}, timeout: opts && opts.timeout || 60 }),
          webSocket: (url) => ({
            send: () => {},
            onMessage: (cb) => ({ dispose: () => {} }),
            onError: (cb) => ({ dispose: () => {} }),
            close: () => {},
          }),
        };

        // ── fs ──────────────────────────────────────────────────────────
        const fs = {
          readFile: (path) => invoke('fs.readFile', { path: String(path) }),
          writeFile: (path, data) => invoke('fs.writeFile', { path: String(path), data: String(data) }),
          appendFile: (path, data) => invoke('fs.appendFile', { path: String(path), data: String(data) }),
          deleteFile: (path) => invoke('fs.deleteFile', { path: String(path) }),
          deleteDir: (path) => invoke('fs.deleteDir', { path: String(path) }),
          delete: (path) => invoke('fs.delete', { path: String(path) }),
          createDir: (path) => invoke('fs.createDir', { path: String(path) }),
          exists: (path) => invoke('fs.exists', { path: String(path) }),
          listDir: (path) => invoke('fs.listDir', { path: String(path) }),
          readDir: (path) => invoke('fs.readDir', { path: String(path) }),
          copy: (from, to) => invoke('fs.copy', { from: String(from), to: String(to) }),
          move: (from, to) => invoke('fs.move', { from: String(from), to: String(to) }),
          stat: (path) => invoke('fs.stat', { path: String(path) }),
          watch: (path, cb) => ({ dispose: () => {} }),
          getRoot: () => invoke('fs.getRoot'),
          getCurrent: () => invoke('fs.getCurrent'),
        };

        // ── workspace ───────────────────────────────────────────────────
        const workspace = {
          getRoot: () => invoke('workspace.getRoot'),
          openFile: (path) => invoke('workspace.openFile', { path: String(path) }),
          findFiles: (pattern) => invoke('workspace.findFiles', { pattern: String(pattern || '**/*') }),
          onDidSaveFile: (cb) => on('onSave', cb),
          onDidOpenFile: (cb) => on('onFileOpen', cb),
        };

        // ── terminal ────────────────────────────────────────────────────
        const terminal = {
          run: (cmd, cwd) => invoke('terminal.run', { cmd: String(cmd), cwd: cwd || null }),
          create: (name) => invoke('terminal.create', { name: String(name) }),
          send: (input) => invoke('terminal.send', { input: String(input) }),
          kill: () => invoke('terminal.kill'),
          onOutput: (name, cb) => on('terminal.' + name, cb),
        };

        // ── process ─────────────────────────────────────────────────────
        const process = {
          spawn: (cmd, args, opts) => invoke('process.spawn', {
            cmd: String(cmd),
            args: Array.isArray(args) ? args : [],
            cwd: opts && opts.cwd ? String(opts.cwd) : null,
            env: opts && opts.env ? opts.env : null,
          }),
          exec: (cmd, opts) => invoke('process.exec', {
            cmd: String(cmd),
            cwd: opts && opts.cwd ? String(opts.cwd) : null,
          }),
        };

        // ── settings ────────────────────────────────────────────────────
        const settings = {
          get: (key) => invoke('settings.get', { key: String(key) }),
          set: (key, value) => invoke('settings.set', { key: String(key), value: value }),
          getAll: () => invoke('settings.getAll'),
          onDidChange: (cb) => {
            on('onSettingsChange', cb);
            return { dispose: () => {} };
          },
        };

        // ── commands & hooks ────────────────────────────────────────────
        const commandsApi = {
          registerCommand: (id, cb) => {
            commands.set(id, cb);
            window.flutter_inappwebview.callHandler('host.registerCommand', id);
          },
          register: (id, cb) => commandsApi.registerCommand(id, cb),
          unregister: (id) => {
            if (commands.delete(id)) {
              window.flutter_inappwebview.callHandler('host.unregisterCommand', id);
            }
          },
          executeCommand: (id, ...args) => {
            const cb = commands.get(id);
            return cb ? Promise.resolve(cb(...args)) : Promise.resolve(null);
          },
        };

        // ── assemble ────────────────────────────────────────────────────
        const __libCache = {};
        async function __loadLib(id) {
          id = String(id || '');
          if (__libCache[id]) return __libCache[id].exports;
          const r = await invoke('plugins.requireLib', { id });
          if (!r || !r.code) throw new Error('Library not found: ' + id);
          const mod = { exports: {} };
          __libCache[id] = mod;
          const fn = new Function('module', 'exports', 'xuncode', 'vscode', r.code);
          const res = fn(mod, mod.exports, window.xuncode, window.vscode);
          if (res && typeof res.then === 'function') await res;
          return mod.exports;
        }

        window.xuncode = {
          editor, ui, storage, http, fs, workspace, terminal, process, settings,
          commands: commandsApi,
          hooks: {
            onSave: (cb) => on('onSave', cb),
            onFileOpen: (cb) => on('onFileOpen', cb),
            onEditorChange: (cb) => on('onEditorChange', cb),
            onCursorMove: (cb) => on('onCursorMove', cb),
            onSettingsChange: (cb) => on('onSettingsChange', cb),
          },
          libs: { require: __loadLib },
          plugins: { require: __loadLib },
        };
        window.vscode = window.xuncode;

        // Acode compatibility layer (expanded)
        const __acodeModules = Object.create(null);
        const __acodePluginInits = {};
        const __acodePluginUnmounts = {};

        const acodeFsBase = Object.assign({}, fs, {
          readFile: (path, encoding) => fs.readFile(path),
          writeFile: (path, data) => fs.writeFile(path, data),
          listDir: (path) => fs.listDir(path),
          readdir: (path) => fs.listDir(path),
          lsDir: (path) => fs.listDir(path),
          delete: (path) => fs.deleteFile(path),
          deleteFile: (path) => fs.deleteFile(path),
          stat: (path) => fs.stat(path),
          createFile: async (path, data) => fs.writeFile(path, data ?? ''),
          mkdir: async (path) => fs.createDir(path),
          createDirectory: async (path) => fs.createDir(path),
          rename: (from, to) => fs.move(from, to),
          move: (from, to) => fs.move(from, to),
          copy: (from, to) => fs.copy(from, to),
          copyFile: (from, to) => fs.copy(from, to),
          remove: (path) => fs.delete(path),
          rm: (path) => fs.delete(path),
          unlink: (path) => fs.deleteFile(path),
          rmdir: (path) => fs.deleteDir(path),
          readText: (path) => fs.readFile(path),
          writeText: (path, data) => fs.writeFile(path, data),
          isFile: async path => !!(await fs.stat(path))?.isFile,
          isDirectory: async path => !!(await fs.stat(path))?.isDir,
        });
        const acodeFile = (p) => ({
          readFile: () => acodeFsBase.readFile(p),
          readText: () => acodeFsBase.readFile(p),
          writeFile: (data) => acodeFsBase.writeFile(p, data),
          writeText: (data) => acodeFsBase.writeFile(p, data),
          appendFile: (data) => acodeFsBase.appendFile(p, data),
          delete: () => acodeFsBase.deleteFile(p),
          remove: () => acodeFsBase.deleteFile(p),
          exists: () => acodeFsBase.exists(p),
          stat: () => acodeFsBase.stat(p),
          getMetadata: () => acodeFsBase.stat(p),
          lsDir: () => acodeFsBase.listDir(p),
          listDir: () => acodeFsBase.listDir(p),
          copy: (dest) => acodeFsBase.copy(p, dest),
          copyTo: (dest) => acodeFsBase.copy(p, dest),
          move: (dest) => acodeFsBase.move(p, dest),
          moveTo: (dest) => acodeFsBase.move(p, dest),
          renameTo: (dest) => acodeFsBase.move(p, dest),
          isFile: () => acodeFsBase.isFile(p),
          isDirectory: () => acodeFsBase.isDirectory(p),
          createFile: (name, data) => acodeFsBase.createFile((p.replace(/[\\/]+$/,'') + '/' + String(name||'')).replace(/\\/g,'/'), data),
          name: p.split(/[\\/]/).pop() || '',
          url: p, uri: p, path: p,
        });
        const acodeFs = Object.assign(function(url) {
          const p = String(url || '');
          return Object.assign({}, acodeFsBase, acodeFile(p));
        }, acodeFsBase);

        const acodeSession = {
          getValue: () => editor.getText(),
          setValue: (v) => editor.setText(String(v ?? '')),
          getLine: (l) => editor.getLine(l),
          getLines: () => editor.getLines(),
          getLength: async () => { const lines = await editor.getLines(); return Array.isArray(lines) ? lines.length : 0; },
          setMode: (m) => editor.setLanguage(String(m || 'plaintext')),
          getMode: () => editor.getLanguage(),
          on() {}, off() {}, removeListener() {},
        };
        const acodeEditor = {
          getValue: () => editor.getText(),
          setValue: (v) => editor.setText(String(v ?? '')),
          insert: (v) => editor.insertText(String(v ?? '')),
          replace: (v) => editor.insertText(String(v ?? '')),
          replaceSelection: (v) => editor.insertText(String(v ?? '')),
          getSelection: () => editor.getSelection(),
          getSelectedText: () => editor.getSelection(),
          clearSelection: async () => {
            const p = await editor.getCursorPosition();
            const l = (p && (p.line || p.lineNumber || p.startLine || 1)) || 1;
            const c = (p && (p.column || p.columnNumber || p.startColumn || 1)) || 1;
            return editor.setSelection(l, c, l, c);
          },
          getCursorPosition: () => editor.getCursorPosition(),
          getCursor: () => editor.getCursorPosition(),
          gotoLine: (line, col) => editor.setCursorPosition(Number(line) || 1, Number(col) || 1),
          navigateTo: (line, col) => editor.setCursorPosition(Number(line) || 1, Number(col) || 1),
          moveCursorTo: (line, col) => editor.setCursorPosition(Number(line) || 1, Number(col) || 1),
          scrollToLine: (line, col) => editor.setCursorPosition(Number(line) || 1, Number(col) || 1),
          focus() {}, blur() {}, setReadOnly() {}, setStyle() {}, setOption() {}, setOptions() {},
          getSession: () => acodeSession,
          session: acodeSession,
          commands: {
            addCommand: cmd => acodeCommands.add(cmd),
            removeCommand: cmd => acodeCommands.remove(cmd),
            exec: (name, ...args) => acodeCommands.execute(name, ...args),
          },
          on() {}, off() {}, onDidChange() {}, onDidChangeSelection() {},
        };
        const acodeEditorManager = {
          editor: acodeEditor,
          activeFile: null,
          files: [],
          getFile(test) {
            if (test == null) return this.activeFile;
            return this.files.find(f => f.id === test || f.uri === test || f.name === test);
          },
          addCommand: cmd => acodeCommands.add(cmd),
          removeCommand: cmd => acodeCommands.remove(cmd),
          on(event, listener) {
            if (!listeners.has(event)) listeners.set(event, new Set());
            listeners.get(event).add(listener);
            return () => acodeEditorManager.off(event, listener);
          },
          off(event, listener) { listeners.get(event)?.delete(listener); },
          emit(event, ...args) {
            for (const listener of [...(listeners.get(event) || [])]) {
              try {
                Promise.resolve(listener(...args)).catch(e => __reportPluginError(e, event));
              } catch (e) { __reportPluginError(e, event); }
            }
          },
        };
        const listeners = new Map();
        on('onSave', path => acodeEditorManager.emit('save-file', acodeEditorManager.getFile(path) || path));
        on('onEditorChange', text => acodeEditorManager.emit('change', text));
        on('onCursorMove', pos => acodeEditorManager.emit('cursor-change', pos));

        const descriptors = new Map();
        const acodeCommands = {
          add(command, fn) {
            if (Array.isArray(command)) return command.forEach(c => acodeCommands.add(c));
            const name = typeof command === 'string' ? command : command?.name;
            const handler = fn || command?.exec || command?.run;
            if (!name || typeof handler !== 'function') throw new TypeError('Invalid command');
            const run = typeof command === 'string' ? handler : (...args) => handler.call(command, acodeEditor, ...args);
            descriptors.set(name, typeof command === 'string' ? {name, exec: handler} : command);
            commandsApi.register(name, run);
          },
          remove(command) {
            const name = typeof command === 'string' ? command : command?.name;
            descriptors.delete(name);
            commandsApi.unregister(name);
          },
          execute: (id, ...args) => commandsApi.executeCommand(id, ...args),
        };
        acodeCommands.exec = acodeCommands.execute;
        acodeCommands.addCommand = acodeCommands.add;
        acodeCommands.removeCommand = acodeCommands.remove;
        acodeCommands.registry = {
          add: acodeCommands.add,
          remove: acodeCommands.remove,
          execute(name, view, args) {
            const command = descriptors.get(name);
            if (!command) return false;
            return (command.exec || command.run).call(command, view || acodeEditor, args);
          },
          list: () => Array.from(descriptors.values()),
        };

        const acodeSettings = {
          get: (k) => settings.get(k),
          set: (k, v) => settings.set(k, v),
          update: (k, v) => settings.set(k, v),
          value: {},
        };

        const builtinModules = new Map();
        window.acode = {
          addCommand: acodeCommands.add,
          removeCommand: acodeCommands.remove,
          execCommand: acodeCommands.registry.execute,
          listCommands: acodeCommands.registry.list,
          alert: (...args) => window.acode.require('alert')(...args),
          addIcon() {},
          setLoadingMessage() {},
          define(name, obj) { __acodeModules[String(name).toLowerCase()] = obj; return obj; },
          require(name) {
            name = String(name).toLowerCase();
            if (Object.prototype.hasOwnProperty.call(__acodeModules, name)) return __acodeModules[name];
            if (builtinModules.size) return builtinModules.get(name) || null;
            const map = {
              fs: acodeFs,
              fsOperation: acodeFs,
              settings: acodeSettings,
              appSettings: acodeSettings,
              toast: (msg) => ui.showMessage(String(msg ?? '')),
              alert: (title, msg) => ui.showMessage(String(msg ?? title ?? '')),
              confirm: async (title, msg) => !!(await ui.showQuickPick(['OK','Cancel'], {title: String(msg ?? title ?? 'Confirm')}) === 'OK'),
              prompt: (title, opts) => ui.showInputBox({title, placeholder: opts?.placeholder || (typeof opts === 'string' ? opts : ''), value: opts?.defaultValue ?? opts?.value}),
              select: (title, items) => ui.showQuickPick((items || []).map((i) => typeof i === 'string' ? i : (i?.value ?? i?.text ?? i?.name ?? String(i))), {title}),
              loader: { create(){ return { show(){}, hide(){}, destroy(){} }; }, show(){}, hide(){} },
              editorManager: acodeEditorManager,
              commands: acodeCommands,
              contextMenu: {
                add(name, items) {
                  try {
                    const arr = Array.isArray(items) ? items : [];
                    arr.forEach((it, i) => {
                      if (!it) return;
                      const id = String(it.id || it.name || ('ctx.' + name + '.' + i));
                      const title = String(it.text || it.name || id);
                      const fn = typeof it.onclick === 'function' ? it.onclick : (typeof it.action === 'function' ? it.action : null);
                      if (fn) commandsApi.register('context.' + id, async (...args) => fn(...args));
                      // also register a visible command name
                      if (fn) commandsApi.register(title, async (...args) => fn(...args));
                    });
                  } catch (_) {}
                  return () => {};
                },
                remove() {}
              },
              sideButton: function(opts){
                opts = opts || {};
                const text = String(opts.text || opts.name || 'Plugin');
                const id = 'side.' + text.toLowerCase().replace(/[^a-z0-9]+/g,'_');
                let onclick = typeof opts.onclick === 'function' ? opts.onclick : null;
                const api = {
                  show(){ if (onclick) { try { commandsApi.register(id, async (...args)=>onclick(...args)); commandsApi.register(text, async (...args)=>onclick(...args)); } catch(_){} } },
                  hide(){ try { commandsApi.unregister(id); commandsApi.unregister(text); } catch(_){} },
                  remove(){ try { commandsApi.unregister(id); commandsApi.unregister(text); } catch(_){} },
                  onClick(fn){ onclick = typeof fn === 'function' ? fn : onclick; this.show(); }
                };
                if (onclick) api.show();
                return api;
              },
              fileList: [],
              actionStack: (() => {
                const stack = [];
                return {
                  push(action) { if (action) stack.push(action); return action; },
                  pop() { return stack.pop(); },
                  remove(action) { const i = stack.indexOf(action); if (i >= 0) stack.splice(i, 1); },
                  get(id) { return stack.find(a => a && (a.id === id || a.name === id)) || null; },
                  has(id) { return !!this.get(id); },
                  clear() { stack.length = 0; },
                  list() { return stack.slice(); },
                };
              })(),
              pushNotification: (n) => ui.showMessage(String((n && (n.message || n.title)) || n || '')),
              notification: {
                push: (n) => ui.showMessage(String((n && (n.message || n.title)) || n || '')),
                clear() {},
                get() { return []; },
              },
              EditorFile: function(path, opts) {
                this.path = String(path || '');
                this.uri = this.path;
                this.name = this.path.split(/[\\/]/).pop() || '';
                this.filename = this.name;
                this.id = this.path;
                this.location = this.path;
                this.session = {};
                this.options = opts || {};
                this.write = async () => {};
                this.save = async () => {};
                this.readFile = async () => '';
                this.remove = async () => {};
              },
              url: { open: (u) => window.open(String(u||''), '_blank'), basename:(p)=>String(p||'').split(/[\\/]/).pop()||'', dirname:(p)=>String(p||'').replace(/[\\/][^\\/]*$/,'') },
              openFolder: { add() {}, remove() {} },
              themes: (() => {
                const store = {};
                return {
                  add(name, theme) { store[String(name)] = theme || {}; },
                  update(name, theme) { store[String(name)] = Object.assign(store[String(name)] || {}, theme || {}); },
                  get(name) { return arguments.length ? store[String(name)] : store; },
                  remove(name) { delete store[String(name)]; },
                  list: store,
                };
              })(),
              editorThemes: {
                get list() { return map ? map.themes.list : {}; },
                add(name, theme) { const m = map.themes; if (m && m.add) m.add(name, theme); },
                get(name) { const m = map.themes; return m && m.get ? m.get(name) : null; },
                remove(name) { const m = map.themes; if (m && m.remove) m.remove(name); },
              },
              editorLanguages: { add() {}, remove() {}, get() { return null; }, list: [] },
              fonts: { add() {}, get() { return []; } },
              helpers: { uuid(){ return 'id-'+Math.random().toString(16).slice(2); } },
            };
            for (const [key, value] of Object.entries(map)) builtinModules.set(key.toLowerCase(), value);
            return builtinModules.get(name) || null;
          },
          setPluginInit(id, initFn, settings) {
            __acodePluginInits[id] = initFn;
            if (typeof settings === 'function' || typeof settings?.show === 'function' || typeof settings?.open === 'function') {
              try {
                const cmdId = 'acode.settings.' + String(id || 'plugin');
                commandsApi.register(cmdId, async () => {
                  try {
                    if (typeof settings.show === 'function') return await settings.show();
                    if (typeof settings.open === 'function') return await settings.open();
                    if (typeof settings === 'function') return await settings();
                  } catch (e) { console.error('acode settings open failed', e); }
                });
              } catch (_) {}
            }
          },
          setPluginUnmount(id, unmountFn) { __acodePluginUnmounts[id] = unmountFn; },
          exec: async (cmd, ...args) => acodeCommands.execute(cmd, ...args),
        };
        window.editorManager = acodeEditorManager;
        window.Acode = window.acode;

        window.__xuncode_setActiveFile = function(meta) {
          meta = meta || {};
          const name = String(meta.name || '');
          const path = String(meta.path || meta.uri || '');
          const language = String(meta.language || '');
          window.__xc_activeName = name;
          window.__xc_activePath = path;
          window.__xc_activeLanguage = language;
          const previous = acodeEditorManager.activeFile;
          const file = path || name ? {
            name, filename: name, id: path || name, location: path, uri: path,
            path, language, session: acodeSession,
          } : null;
          acodeEditorManager.activeFile = file;
          acodeEditorManager.files = file ? [file] : [];
          if (previous?.id !== file?.id) acodeEditorManager.emit('switch-file', file);
        };

        const moduleObj = { exports: {} };
        window.module = moduleObj;
        window.exports = moduleObj.exports;

        const __acodeCacheKey = '__xc_acode_cache_' + String(window.__xc_pluginId || 'plugin');
        const __acodeCacheMem = {};
        const __acodeCacheObj = {
          uri: 'cache://' + String(window.__xc_pluginId || 'plugin'),
          readText: async () => {
            try { return localStorage.getItem(__acodeCacheKey) || ''; } catch (_) { return __acodeCacheMem[__acodeCacheKey] || ''; }
          },
          writeText: async (t) => {
            try { localStorage.setItem(__acodeCacheKey, String(t ?? '')); } catch (_) { __acodeCacheMem[__acodeCacheKey] = String(t ?? ''); }
          },
          exists: async () => {
            try { return localStorage.getItem(__acodeCacheKey) !== null; } catch (_) { return Object.prototype.hasOwnProperty.call(__acodeCacheMem, __acodeCacheKey); }
          },
          delete: async () => {
            try { localStorage.removeItem(__acodeCacheKey); } catch (_) { delete __acodeCacheMem[__acodeCacheKey]; }
          },
          remove: async () => {
            try { localStorage.removeItem(__acodeCacheKey); } catch (_) { delete __acodeCacheMem[__acodeCacheKey]; }
          },
          readJSON: async () => {
            const raw = await __acodeCacheObj.readText();
            try { return raw ? JSON.parse(raw) : {}; } catch (_) { return {}; }
          },
          writeJSON: async (obj) => __acodeCacheObj.writeText(JSON.stringify(obj ?? {})),
        };
        __acodeCacheObj.readFile = __acodeCacheObj.readText;
        __acodeCacheObj.writeFile = __acodeCacheObj.writeText;
        let __acodePageEl = document.getElementById('acode-page');
        if (!__acodePageEl) {
          __acodePageEl = document.createElement('div');
          __acodePageEl.id = 'acode-page';
          __acodePageEl.style.cssText = 'display:none;position:fixed;inset:0;z-index:99999;background:#1e1e1e;color:#d4d4d4;overflow:auto;';
          document.body.appendChild(__acodePageEl);
        }
        window.__acode_showPage = function () { __acodePageEl.style.display = 'block'; };
        window.__acode_hidePage = function () { __acodePageEl.style.display = 'none'; };

        window.__plugin_activate = async function () {
          const ex = window.module.exports || window.exports || {};
          window.__plugin_exports = ex;
          if (typeof ex.activate === 'function') return ex.activate(window.xuncode);
          const baseUrl = 'plugins/' + String(window.__xc_pluginId || 'plugin') + '/';
          for (const fn of Object.values(__acodePluginInits)) {
            if (typeof fn === 'function') {
              await fn(baseUrl, __acodePageEl, {
                cacheFileUrl: __acodeCacheObj.uri, cacheFile: __acodeCacheObj,
              });
            }
          }
        };

        window.__plugin_deactivate = async function () {
          try {
            const ex = window.__plugin_exports || window.module.exports || window.exports || {};
            if (typeof ex.deactivate === 'function') await ex.deactivate();
          } catch (e) { console.error('plugin deactivate failed', e); }
          try {
            const ids = Object.keys(__acodePluginUnmounts || {});
            for (const id of ids) {
              try { typeof __acodePluginUnmounts[id] === 'function' && await __acodePluginUnmounts[id](); } catch (e) { console.error('acode unmount failed', e); }
            }
          } catch (_) {}
        };
      })();
    ''';
    return '''
<!DOCTYPE html>
<html><head><meta charset="utf-8"></head><body>
<script>window.__xc_pluginId = $pluginJson;</script>
<script>$runtime</script>
<script>
window.__xuncode_setActiveFile($initialJson);
window.__startPlugin = async function () {
  ${code.replaceAll(RegExp(r'</script', caseSensitive: false), r'<\/script')}
  await window.__plugin_activate();
};
</script>
</body></html>
''';
  }
}
