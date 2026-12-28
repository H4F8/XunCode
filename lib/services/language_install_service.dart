import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/language.dart';
import 'file_service.dart';
import 'http_client.dart';
import 'rust_core.dart';
import 'terminal_service.dart';

typedef ProgressCb = void Function(double progress, String stage);

/// Скачивает / удаляет / перечисляет среды программирования.
///
/// Хранит:
///  • Бинарники / распакованные тулчейны:
///    `<privateRoot>/languages/<id>/`
///  • JSON-список пользовательских языков в SharedPreferences под ключом
///    `languages.custom`.
///  • Маркер `installed.json` внутри папки языка с реальной версией и URL,
///    из которого был установлен.
class LanguageInstallService extends ChangeNotifier {
  LanguageInstallService._();
  static final LanguageInstallService instance = LanguageInstallService._();

  static const _customKey = 'languages.custom';
  static const _registryOverrideKey = 'languages.registryOverride';

  List<Language> _custom = const [];
  Map<String, String> _registryOverride = const {};
  bool _loaded = false;

  /// Все известные языки: встроенные + пользовательские. Дубликаты по `id`
  /// исключаются — пользовательский с тем же id перебивает встроенный.
  List<Language> get allKnown {
    final byId = <String, Language>{};
    for (final b in builtinLanguages) {
      byId[b.id] = b;
    }
    for (final c in _custom) {
      byId[c.id] = c;
    }
    return byId.values.toList();
  }

  List<Language> get builtin => List.unmodifiable(builtinLanguages);
  List<Language> get custom => List.unmodifiable(_custom);

  Future<void> init() async {
    if (_loaded) return;
    final prefs = await SharedPreferences.getInstance();
    _custom = Language.decodeList(prefs.getString(_customKey) ?? '');
    final raw = prefs.getString(_registryOverrideKey) ?? '';
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          _registryOverride = decoded.map(
              (k, v) => MapEntry(k.toString(), v.toString()));
        }
      } catch (_) {}
    }
    _loaded = true;
  }

  // ── Custom language CRUD ──────────────────────────────────────────────

  Future<void> addCustom(Language lang) async {
    final filtered = _custom.where((l) => l.id != lang.id).toList()
      ..add(lang.copyWith(builtin: false));
    _custom = filtered;
    await _persistCustom();
    notifyListeners();
  }

  Future<void> removeCustom(String id) async {
    _custom = _custom.where((l) => l.id != id).toList();
    await _persistCustom();
    await _deleteInstallDir(id);
    notifyListeners();
  }

  Future<void> _persistCustom() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_customKey, Language.encodeList(_custom));
  }

  // ── Install / uninstall ──────────────────────────────────────────────

  bool isInstalledSync(String id) {
    return File('${FileService.languagesInstallDir}/$id/installed.json')
        .existsSync();
  }

  Future<bool> isInstalled(String id) async {
    return File('${FileService.languagesInstallDir}/$id/installed.json')
        .exists();
  }

  String installPathOf(String id) =>
      '${FileService.languagesInstallDir}/$id';

  /// Скачивает архив языка и распаковывает в `<privateRoot>/languages/<id>/`.
  /// Поддерживает `.tar.gz` / `.tgz`, `.tar.xz`, `.tar`, `.zip`. Идемпотентно:
  /// если уже установлен — возвращает true сразу.
  /// Скачивает архив языка и распаковывает в `<privateRoot>/languages/<id>/`.
  /// Поддерживает `.tar.gz` / `.tgz`, `.tar.xz`, `.tar`, `.zip`.
  /// Если уже установлено — вернёт true сразу.
  ///
  /// Сначала пробует установку через Rust PTY (host shell) — скачивание/распаковка
  /// выполняются нативными инструментами (busybox/wget/curl + tar), без OOM в Dart.
  /// Если PTY-путь недоступен, падает обратно на Dart download + extract.
  Future<bool> install(Language lang, {ProgressCb? onProgress}) async {
    final dir = Directory(installPathOf(lang.id));
    if (await isInstalled(lang.id)) return true;
    await FileService.ensureLayout();
    await Directory(FileService.languagesInstallDir).create(recursive: true);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    await dir.create(recursive: true);

    try {
      if (lang.installMethod == 'apk') {
        await _installViaApk(lang, dir, onProgress);
      } else {
        await _installViaPty(lang, dir, onProgress);
      }
    } catch (ptyErr) {
      if (lang.installMethod == 'apk') {
        // Для apk нет Dart-fallback'а — нужен proot/Alpine.
        try { if (await dir.exists()) await dir.delete(recursive: true); } catch (_) {}
        rethrow;
      }
      // Fallback: старый Dart-путь (скачивание в файл + распаковка).
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
      await dir.create(recursive: true);
      await _installViaDart(lang, dir, onProgress, ptyErr);
    }

    final marker = File('${dir.path}/installed.json');
    await marker.writeAsString(jsonEncode(lang.toJson()));
    onProgress?.call(1.0, 'Done');
    notifyListeners();
    return true;
  }

  Future<void> _installViaDart(
    Language lang,
    Directory dir,
    ProgressCb? onProgress,
    Object ptyErr,
  ) async {
    final archivePath = _archivePathFor(lang);
    await _silent(() => File(archivePath).delete());

    onProgress?.call(0, 'Resolving');
    final dio = AppHttp.dio();
    try {
      await dio.download(
        lang.url,
        archivePath,
        onReceiveProgress: (received, total) {
          if (total > 0 && onProgress != null) {
            onProgress(received / total, 'Downloading');
          }
        },
      );
    } catch (e) {
      await _silent(() => File(archivePath).delete());
      throw 'Download failed (PTY fallback also failed: $ptyErr): $e';
    }

    onProgress?.call(0, 'Extracting');
    try {
      var extracted = false;
      if (RustCore.isAvailable) {
        try {
          await RustCore.extractArchive(archivePath, dir.path);
          extracted =
              dir.existsSync() && dir.listSync(recursive: true).isNotEmpty;
        } catch (_) {
          extracted = false;
        }
      }
      if (!extracted) {
        // Очищаем возможные частичные файлы перед Dart-fallback.
        await _silent(() async {
          if (await dir.exists()) await dir.delete(recursive: true);
          return null;
        });
        await dir.create(recursive: true);
        await compute(_extractInIsolate, <String, String>{
          'archivePath': archivePath,
          'outDir': dir.path,
          'tmpDir': FileService.tmpDir,
        }).timeout(const Duration(seconds: 900),
            onTimeout: () => throw 'Extraction timed out (>15 min)');
      }
      onProgress?.call(1.0, 'Extracting');

      final hasFiles =
          dir.existsSync() && dir.listSync(recursive: true).isNotEmpty;
      if (!hasFiles) throw 'Extraction produced no files';
    } catch (e) {
      await _silent(() => dir.delete(recursive: true));
      throw 'Extraction failed (PTY fallback also failed: $ptyErr): $e';
    } finally {
      await _silent(() => File(archivePath).delete());
    }
  }

  Future<void> _installViaApk(
    Language lang,
    Directory dir,
    ProgressCb? onProgress,
  ) async {
    onProgress?.call(0.02, 'Starting Alpine (proot)');
    final pkgs = (lang.apkPackages ?? '').trim();
    if (pkgs.isEmpty) throw 'No apk packages specified for ${lang.id}';

    final session = await TerminalBridge.create(
      id: 'lang-apk-${lang.id}-${DateTime.now().millisecondsSinceEpoch}',
      cols: 80,
      rows: 24,
    );

    final done = Completer<int>();
    final buf = StringBuffer();
    final sub = session.output.listen((chunk) {
      buf.write(chunk);
      final all = buf.toString();
      if (all.contains('__XC_APK_STAGE__:update')) {
        onProgress?.call(0.1, 'apk update');
      }
      if (all.contains('__XC_APK_STAGE__:install')) {
        onProgress?.call(0.4, 'apk add');
      }
      final m = RegExp(r'__XC_APK_DONE__:(-?\d+)').firstMatch(all);
      if (m != null && !done.isCompleted) {
        done.complete(int.tryParse(m.group(1) ?? '1') ?? 1);
      }
    });

    try {
      // Запускаем внутри Alpine/proot. Маркеры печатаем после команд.
      final cmd = [
        'echo __XC_APK_STAGE__:update',
        'apk update >/tmp/xuncode-apk-${lang.id}.log 2>&1',
        'echo __XC_APK_STAGE__:install',
        'apk add --no-cache $pkgs >>/tmp/xuncode-apk-${lang.id}.log 2>&1',
        'echo __XC_APK_DONE__:\$?',
      ].join(' && ');
      // Даём оболочке время стартовать.
      await Future.delayed(const Duration(milliseconds: 1200));
      onProgress?.call(0.05, 'apk update');
      await session.write('$cmd\n');
      // Фоллбек: если команда упала на &&, всё равно сообщим код.
      await session.write('echo __XC_APK_DONE__:\$?\n');

      final code = await done.future.timeout(const Duration(minutes: 15), onTimeout: () => -2);
      if (code != 0) {
        final tail = buf.toString();
        final short = tail.length > 800 ? tail.substring(tail.length - 800) : tail;
        throw 'apk install failed (exit $code): $short';
      }
      onProgress?.call(0.95, 'apk add');
    } finally {
      await sub.cancel();
      try { await session.kill(); } catch (_) {}
    }
  }

  Future<void> _installViaPty(
    Language lang,
    Directory dir,
    ProgressCb? onProgress,
  ) async {
    onProgress?.call(0.02, 'Starting PTY');

    final archivePath = _archivePathFor(lang);
    await _silent(() => File(archivePath).delete());
    final statusPath = '${FileService.tmpDir}/lang-install-${lang.id}.status';
    await _silent(() => File(statusPath).delete());

    final lower = archivePath.toLowerCase();
    final extractCmd = lower.endsWith('.zip')
        ? "unzip -o '$archivePath' -d '${dir.path}'"
        : (lower.endsWith('.tar.xz') || lower.endsWith('.txz'))
            ? "tar -xJf '$archivePath' -C '${dir.path}' || tar -xf '$archivePath' -C '${dir.path}'"
            : "tar -xzf '$archivePath' -C '${dir.path}' || tar -xf '$archivePath' -C '${dir.path}'";

    final downloadCmd = [
      "if command -v curl >/dev/null 2>&1; then curl -L --fail --retry 3 -o '$archivePath' '${lang.url}';",
      "elif command -v wget >/dev/null 2>&1; then wget -O '$archivePath' '${lang.url}';",
      "elif command -v busybox >/dev/null 2>&1; then busybox wget -O '$archivePath' '${lang.url}';",
      "elif [ -x /system/bin/wget ]; then /system/bin/wget -O '$archivePath' '${lang.url}';",
      "else echo '__XC_NO_DL__'; exit 127; fi",
    ].join(' ');

    final script = [
      "( mkdir -p '${dir.path}'",
      downloadCmd,
      "echo __XC_STAGE__:extracting",
      extractCmd,
      "rm -f '$archivePath'",
      "echo __XC_DONE__:0 ) || echo __XC_DONE__:\$?",
    ].join(' && ');
    final session = await TerminalBridge.createUnsandboxed(
      id: 'lang-${lang.id}-${DateTime.now().millisecondsSinceEpoch}',
      cols: 80,
      rows: 24,
    );

    final done = Completer<int>();
    var sawExtracting = false;
    final buf = StringBuffer();
    final sub = session.output.listen((chunk) {
      buf.write(chunk);
      final all = buf.toString();
      if (!sawExtracting && all.contains('__XC_STAGE__:extracting')) {
        sawExtracting = true;
        onProgress?.call(0.85, 'Extracting');
      }
      final m = RegExp(r'__XC_DONE__:(-?\d+)').firstMatch(all);
      if (m != null && !done.isCompleted) {
        done.complete(int.tryParse(m.group(1) ?? '1') ?? 1);
      }
      if (all.contains('__XC_NO_DL__') && !done.isCompleted) {
        done.complete(127);
      }
      if (!sawExtracting) onProgress?.call(0.2, 'Downloading (PTY)');
    });
    try {
      onProgress?.call(0.05, 'Downloading (PTY)');
      await session.write('$script; echo __XC_DONE__:\$?\n');
      final code = await done.future.timeout(const Duration(minutes: 20), onTimeout: () => -2);
      if (code != 0) {
        throw 'PTY install command failed (exit $code)';
      }
      final hasFiles = dir.existsSync() && dir.listSync(recursive: true).isNotEmpty;
      if (!hasFiles) {
        throw 'PTY install produced no files';
      }
    } finally {
      await sub.cancel();
      try { await session.kill(); } catch (_) {}
      await _silent(() => File(archivePath).delete());
      await _silent(() => File(statusPath).delete());
    }
  }
  Future<void> uninstall(String id) async {
    await _deleteInstallDir(id);
    notifyListeners();
  }

  Future<void> _deleteInstallDir(String id) async {
    final dir = Directory(installPathOf(id));
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }

  // ── Registry override ────────────────────────────────────────────────

  /// Эффективный URL реестра для языка с учётом пользовательского override'а.
  String? registryFor(Language lang) =>
      _registryOverride[lang.id] ?? lang.registry;

  Future<void> setRegistryOverride(String id, String? url) async {
    final next = Map<String, String>.from(_registryOverride);
    if (url == null || url.isEmpty) {
      next.remove(id);
    } else {
      next[id] = url;
    }
    _registryOverride = next;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_registryOverrideKey, jsonEncode(next));
    notifyListeners();
  }

  // ── Helpers ──────────────────────────────────────────────────────────

  String _archivePathFor(Language lang) {
    final uri = Uri.tryParse(lang.url);
    var name = (uri?.pathSegments.isNotEmpty ?? false)
        ? uri!.pathSegments.last
        : '${lang.id}.archive';
    name = name.toLowerCase();
    // Сохраняем реальное расширение, чтобы system tar / формат-детектор
    // выбрали правильный путь (иначе .archive ломает распаковку больших tar.gz).
    final hasKnownExt = name.endsWith('.tar.gz') ||
        name.endsWith('.tgz') ||
        name.endsWith('.tar.xz') ||
        name.endsWith('.txz') ||
        name.endsWith('.tar') ||
        name.endsWith('.zip');
    if (!hasKnownExt) name = '${lang.id}.archive';
    return '${FileService.tmpDir}/$name';
  }

  Future<void> _silent(Future<Object?> Function() block) async {
    try {
      await block();
    } catch (_) {}
  }

  @visibleForTesting
  void debugReset() {
    _custom = const [];
    _registryOverride = const {};
    _loaded = false;
  }
}

/// Точка входа для compute(). Выполняется в отдельном изоляте, поэтому не
/// имеет доступа ни к UI, ни к статикам Flutter — только чистая работа с
/// файлами. Возвращает `'ok'` или бросает исключение со строковым описанием.
String _extractInIsolate(Map<String, String> args) {
  final archivePath = args['archivePath']!;
  final outDir = args['outDir']!;
  final tmpDir = args['tmpDir']!;
  final lower = archivePath.toLowerCase();

  // Основной путь — системный tar (toybox на Android, GNU tar на desktop):
  // стримит с диска, сохраняет симлинки и права исполнения и не грузит
  // распакованное содержимое в память. Прежний вариант через decodeBuffer()
  // держал весь распакованный tar в ОЗУ — rust (~1.3 ГБ) или jdk убивался
  // Android'ом по OOM, и установка «молча» не доходила до конца.
  final viaTar = _trySystemTar(archivePath, outDir, lower);
  if (viaTar != null) return viaTar;

  Archive archive;
  if (lower.endsWith('.tar.gz') || lower.endsWith('.tgz') ||
      lower.endsWith('.archive')) {
    final input = InputFileStream(archivePath);
    final tarPath = '$tmpDir/${_basenameOf(archivePath)}.tar';
    try {
      final out = OutputFileStream(tarPath);
      try {
        GZipDecoder().decodeStream(input, out);
      } finally {
        out.closeSync();
      }
      final tarStream = InputFileStream(tarPath);
      try {
        archive = TarDecoder().decodeBuffer(tarStream);
        _writeArchiveSync(archive, outDir);
      } finally {
        tarStream.closeSync();
      }
      try { File(tarPath).deleteSync(); } catch (_) {}
      return 'ok';
    } catch (_) {
      try { File(tarPath).deleteSync(); } catch (_) {}
      // Не gzip — пробуем дальше.
    } finally {
      input.closeSync();
    }
  }
  if (lower.endsWith('.tar.xz') || lower.endsWith('.txz')) {
    // archive 3.6.x: XZDecoder работает только с byte-buffers.
    final bytes = File(archivePath).readAsBytesSync();
    final decodedBytes = XZDecoder().decodeBytes(bytes);
    archive = TarDecoder().decodeBytes(decodedBytes);
    _writeArchiveSync(archive, outDir);
    return 'ok';
  }
  final input = InputFileStream(archivePath);
  try {
    if (lower.endsWith('.tar')) {
      archive = TarDecoder().decodeBuffer(input);
      _writeArchiveSync(archive, outDir);
      return 'ok';
    }
    if (lower.endsWith('.zip') || lower.endsWith('.archive')) {
      archive = ZipDecoder().decodeBuffer(input);
      _writeArchiveSync(archive, outDir);
      return 'ok';
    }
    throw 'Unsupported archive format: $archivePath';
  } finally {
    input.closeSync();
  }
}

/// Пытается распаковать системным tar. Возвращает 'ok' при успехе,
/// null — если tar недоступен или не справился (тогда fallback на Dart).
String? _trySystemTar(String archivePath, String outDir, String lower) {
  final candidates = <List<String>>[];

  void add(String flags) {
    // Android app process PATH может не содержать tar; пробуем типичные пути.
    for (final bin in const [
      'tar',
      '/system/bin/tar',
      'toybox',
      '/system/bin/toybox',
      'busybox',
      '/system/bin/busybox',
    ]) {
      if (bin == 'toybox' || bin == '/system/bin/toybox') {
        candidates.add([bin, 'tar', flags, archivePath, '-C', outDir]);
      } else {
        candidates.add([bin, flags, archivePath, '-C', outDir]);
      }
    }
  }

  if (lower.endsWith('.tar.gz') || lower.endsWith('.tgz')) {
    add('-xzf');
    add('-xf'); // fallback: tar сам определит gzip
  } else if (lower.endsWith('.tar.xz') || lower.endsWith('.txz')) {
    add('-xJf');
    add('-xf');
  } else if (lower.endsWith('.tar')) {
    add('-xf');
  } else if (lower.endsWith('.zip')) {
    return null; // zip не tar
  } else {
    // Неизвестное расширение (.archive): пробуем по сигнатуре/наугад.
    final magic = _sniffArchiveKind(archivePath);
    if (magic == 'zip') return null;
    if (magic == 'gzip' || magic == 'tar' || magic == 'unknown') {
      add('-xzf');
      add('-xf');
    } else if (magic == 'xz') {
      add('-xJf');
      add('-xf');
    }
  }

  for (final cmd in candidates) {
    try {
      final res = Process.runSync(cmd.first, cmd.skip(1).toList());
      if (res.exitCode == 0 &&
          Directory(outDir).existsSync() &&
          Directory(outDir).listSync().isNotEmpty) {
        return 'ok';
      }
    } catch (_) {}
  }
  return null;
}

String _sniffArchiveKind(String path) {
  try {
    final raf = File(path).openSync();
    try {
      final header = raf.readSync(8);
      if (header.length >= 2 && header[0] == 0x1f && header[1] == 0x8b) return 'gzip';
      if (header.length >= 6 &&
          header[0] == 0xFD &&
          header[1] == 0x37 &&
          header[2] == 0x7A &&
          header[3] == 0x58 &&
          header[4] == 0x5A &&
          header[5] == 0x00) {
        return 'xz';
      }
      if (header.length >= 4 &&
          header[0] == 0x50 &&
          header[1] == 0x4B &&
          (header[2] == 0x03 || header[2] == 0x05 || header[2] == 0x07) &&
          (header[3] == 0x04 || header[3] == 0x06 || header[3] == 0x08)) {
        return 'zip';
      }
      // tar "ustar" magic at offset 257
      try {
        raf.setPositionSync(257);
        final ustar = raf.readSync(5);
        if (ustar.length == 5 &&
            ustar[0] == 0x75 &&
            ustar[1] == 0x73 &&
            ustar[2] == 0x74 &&
            ustar[3] == 0x61 &&
            ustar[4] == 0x72) {
          return 'tar';
        }
      } catch (_) {}
      return 'unknown';
    } finally {
      raf.closeSync();
    }
  } catch (_) {
    return 'unknown';
  }
}
void _writeArchiveSync(Archive archive, String outDir) {
  final executables = <String>[];
  final links = <MapEntry<String, String>>[];
  for (final entry in archive) {
    final name = entry.name.replaceAll('\\', '/');
    if (name.startsWith('/') || name.contains('../')) continue;
    final outPath = '$outDir/$name';
    if (entry.isSymbolicLink) {
      links.add(MapEntry(outPath, entry.nameOfLinkedFile));
      continue;
    }
    if (entry.isFile) {
      final f = File(outPath);
      f.parent.createSync(recursive: true);
      f.writeAsBytesSync(entry.content as List<int>, flush: false);
      if ((entry.mode & 0x40) != 0) executables.add(outPath); // 0o100: owner-x
    } else {
      Directory(outPath).createSync(recursive: true);
    }
  }
  // Симлинки: dart:io Link работает и на Android (обычный syscall).
  for (final l in links) {
    try {
      final existing = File(l.key);
      if (existing.existsSync()) existing.deleteSync();
      Link(l.key).createSync(l.value);
    } catch (_) {}
  }
  // Права исполнения: без них bin/java, bin/go и т.п. не запускаются.
  for (var i = 0; i < executables.length; i += 400) {
    final chunk = executables.skip(i).take(400).toList();
    try {
      Process.runSync('chmod', ['755', ...chunk]);
    } catch (_) {}
  }
}

String _basenameOf(String p) => p.split(Platform.pathSeparator).last;
