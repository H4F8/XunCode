import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'file_service.dart';
import 'http_client.dart';

const _kEmbeddedRootfsAsset = 'assets/rootfs';

/// Платформо-зависимый терминальный мост.
///
/// На Android сессии обслуживает нативное Rust-ядро (`libxuncode_core.so`)
/// через JNI: настоящий PTY, неблокирующее чтение сырых байт, инкрементальный
/// UTF-8 декодер и корректный resize. PRoot + Alpine запускается из Rust,
/// ограниченный `/system/bin/sh` — тоже через PTY.
///
/// Раньше здесь был AXS-сервер с WebSocket-подключением прямо из WebView;
/// от него остались только структуры данных и rootfs-хелперы.
class TerminalBridge {
  static const _method = MethodChannel('com.xunkal1.xuncode/terminal');
  static const _events = EventChannel('com.xunkal1.xuncode/terminal/events');

  static bool get _isDesktop =>
      !kIsWeb && (Platform.isLinux || Platform.isMacOS || Platform.isWindows);

  // ── Rootfs paths ──────────────────────────────────────────────────

  /// Путь к rootfs Alpine.
  static Future<String> rootfsPath() async {
    if (_isDesktop) {
      final dir = await getApplicationSupportDirectory();
      final rootfs = Directory('${dir.path}/rootfs');
      if (!await rootfs.exists()) await rootfs.create(recursive: true);
      return rootfs.path;
    }
    return await _method.invokeMethod<String>('rootfsPath') ?? '';
  }

  /// Внутренний app-private tmp (filesDir/tmp): поддерживает симлинки.
  static Future<String> _internalTmpDir() async {
    try {
      final p = await _method.invokeMethod<String>('internalTmpDir');
      if (p != null && p.isNotEmpty) {
        final d = Directory(p);
        if (!await d.exists()) await d.create(recursive: true);
        return p;
      }
    } catch (_) {}
    await FileService.ensureLayout();
    final d = Directory(FileService.tmpDir);
    if (!await d.exists()) await d.create(recursive: true);
    return d.path;
  }

  /// Отдельный tmp для PRoot (распаковка загрузчика и пр.).
  static Future<String> _prootTmpDir() async {
    try {
      final p = await _method.invokeMethod<String>('prootTmpDir');
      if (p != null && p.isNotEmpty) {
        final d = Directory(p);
        if (!await d.exists()) await d.create(recursive: true);
        return p;
      }
    } catch (_) {}
    final base = await _internalTmpDir();
    final d = Directory('$base/proot-tmp');
    if (!await d.exists()) await d.create(recursive: true);
    return d.path;
  }

  // ── Alpine rootfs ─────────────────────────────────────────────────

  static Future<bool> isAlpineInstalled() async {
    if (_isDesktop) return true;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('alpine.installed') == true) {
      try {
        final root = await rootfsPath();
        if (root.isNotEmpty && await isRootfsHealthy(root)) {
          final marker = File('$root/.installed');
          if (!await marker.exists()) {
            await marker.writeAsString('ok');
          }
          return true;
        }
      } catch (_) {}
      // Маркер есть, но rootfs бит (наследие старого распаковщика) —
      // сбрасываем и переустанавливаем при следующем запуске.
      await prefs.setBool('alpine.installed', false);
    }
    final v = await _method.invokeMethod<bool>('isAlpineInstalled');
    final installed = (v ?? false) && await isRootfsHealthy(await rootfsPath());
    await prefs.setBool('alpine.installed', installed);
    return installed;
  }

  static Future<void> clearAlpineCache() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('alpine.installed', false);
    if (_isDesktop) return;
    try {
      final root = await rootfsPath();
      if (root.isNotEmpty) {
        final dir = Directory(root);
        if (await dir.exists()) await dir.delete(recursive: true);
      }
    } catch (_) {}
    try {
      await _method.invokeMethod('clearRootfs');
    } catch (_) {}
  }

  static Future<void> markAlpineInstalled() async {
    if (_isDesktop) return;
    await _method.invokeMethod('markAlpineInstalled');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('alpine.installed', true);
  }

  /// Возвращает true, если в assets встроен rootfs.
  static Future<bool> hasEmbeddedRootfs() async {
    try {
      final manifest =
          await rootBundle.loadString('$_kEmbeddedRootfsAsset/manifest.json');
      final json = jsonDecode(manifest) as Map<String, dynamic>;
      return json['arch']?.toString().isNotEmpty ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Проверка здоровья rootfs: busybox — непустой файл, /bin/sh существует,
  /// не директория и указывает на busybox. Старые версии распаковщика на
  /// внешнем FUSE-хранилище превращали симлинк /bin/sh → /bin/busybox в
  /// пустой файл/папку, из-за чего proot мгновенно падал.
  @visibleForTesting
  static Future<bool> isRootfsHealthy(String root) async {
    if (root.isEmpty) return false;
    if (!await Directory(root).exists()) return false;

    final busyboxPath = '$root/bin/busybox';
    final busyboxType =
        await FileSystemEntity.type(busyboxPath, followLinks: false);
    if (busyboxType != FileSystemEntityType.file) return false;
    if (await File(busyboxPath).length() <= 0) return false;

    final shPath = '$root/bin/sh';
    final shType = await FileSystemEntity.type(shPath, followLinks: false);
    if (shType == FileSystemEntityType.link) {
      try {
        final target = await Link(shPath).target();
        return target.contains('busybox');
      } catch (_) {
        return false;
      }
    }
    if (shType == FileSystemEntityType.file) {
      return await File(shPath).length() > 0;
    }
    return false;
  }

  static Future<void> _wipeRootfs(String root) async {
    final d = Directory(root);
    if (await d.exists()) {
      try {
        await d.delete(recursive: true);
      } catch (_) {}
    }
    await d.create(recursive: true);
  }

  /// Полный цикл распаковки rootfs: системный tar с проверкой здоровья,
  /// затем чисто-Dart фолбэк. Битый вариант каждый раз стирается заново.
  ///
  /// `-o` (ignore owner) обязателен: без него toybox-tar на Android падает
  /// на chown, а обрыв посреди распаковки ломает симлинки.
  @visibleForTesting
  static Future<void> extractRootfsArchive(
    String gzPath,
    String tarPath,
    String root,
    void Function(double progress, String stage)? onProgress,
  ) async {
    onProgress?.call(0.15, 'Extracting Alpine');
    for (final flags in const ['-xozf', '-xzf', '-xf']) {
      await _wipeRootfs(root);
      try {
        final r = await Process.run('tar', [flags, gzPath, '-C', root]);
        if (r.exitCode == 0 && await isRootfsHealthy(root)) return;
      } catch (_) {}
    }
    await _wipeRootfs(root);
    await _extractTarEntries(tarPath, root, onProgress);
    if (!await isRootfsHealthy(root)) {
      throw StateError(
          'Rootfs extraction failed verification (/bin/sh or /bin/busybox missing)');
    }
  }

  /// Чисто-Dart фолбэк: настоящие симлинки, batched chmod для исполнимых
  /// файлов.
  static Future<void> _extractTarEntries(
    String tarPath,
    String root,
    void Function(double progress, String stage)? onProgress,
  ) async {
    final stream = InputFileStream(tarPath);
    final execPaths = <String>[];
    try {
      final archive = TarDecoder().decodeBuffer(stream);
      final total = archive.length.clamp(1, 1 << 30);
      var done = 0;
      for (final entry in archive) {
        final outPath = '$root/${entry.name}';
        // Важно: у symlink ArchiveFile.isFile == true (isFile в tar — это
        // «не директория»), поэтому симлинк проверяем ПЕРВЫМ.
        if (entry.isSymbolicLink) {
          try {
            await File(outPath).parent.create(recursive: true);
            await Link(outPath).create(entry.nameOfLinkedFile);
          } catch (_) {}
        } else if (entry.isFile) {
          final f = File(outPath);
          await f.parent.create(recursive: true);
          await f.writeAsBytes(entry.content as List<int>, flush: false);
          // 0x40 = owner-exec в правах tar.
          if ((entry.mode & 0x40) != 0) execPaths.add(outPath);
        } else {
          await Directory(outPath).create(recursive: true);
        }
        done++;
        if (done % 200 == 0) onProgress?.call(done / total, 'Extracting Alpine');
      }
    } finally {
      await stream.close();
    }
    for (var i = 0; i < execPaths.length; i += 400) {
      final end = (i + 400).clamp(0, execPaths.length);
      try {
        await Process.run('chmod', ['755', ...execPaths.sublist(i, end)]);
      } catch (_) {}
    }
  }

  static Future<void> extractEmbeddedRootfs(
    void Function(double progress, String stage)? onProgress,
  ) async {
    if (_isDesktop) return;
    final root = await rootfsPath();

    if (await isRootfsHealthy(root)) {
      await markAlpineInstalled();
      return;
    }

    onProgress?.call(0.05, 'Extracting Alpine');
    await _wipeRootfs(root);

    final bytes = await rootBundle.load('$_kEmbeddedRootfsAsset/rootfs.tar.gz');
    final tmpRoot = Directory(await _internalTmpDir());
    final gzPath = '${tmpRoot.path}/embedded-rootfs.tar.gz';
    final tarPath = '${tmpRoot.path}/embedded-rootfs.tar';
    await File(gzPath).writeAsBytes(bytes.buffer.asUint8List());

    final input = InputFileStream(gzPath);
    final output = OutputFileStream(tarPath);
    try {
      GZipDecoder().decodeStream(input, output);
    } finally {
      await input.close();
      await output.close();
    }

    await extractRootfsArchive(gzPath, tarPath, root, onProgress);

    await _silent(() => File(gzPath).delete());
    await _silent(() => File(tarPath).delete());

    onProgress?.call(1.0, 'Extracting Alpine');
    await markAlpineInstalled();
  }

  /// Установка Alpine: сначала пробуем встроенный tar.gz, иначе качаем из сети.
  static Future<void> installAlpine({
    void Function(double progress, String stage)? onProgress,
    CancelToken? cancelToken,
  }) async {
    if (_isDesktop) {
      onProgress?.call(1.0, 'Desktop — uses system shell');
      await markAlpineInstalled();
      return;
    }
    if (await isAlpineInstalled()) return;

    if (await hasEmbeddedRootfs()) {
      await extractEmbeddedRootfs(onProgress);
      return;
    }

    await _downloadAndExtractRootfs(onProgress, cancelToken);
  }

  /// Скачивает Alpine minirootfs из интернета (fallback).
  static Future<void> _downloadAndExtractRootfs(
    void Function(double progress, String stage)? onProgress,
    CancelToken? cancelToken,
  ) async {
    final root = await rootfsPath();
    final rootDir = Directory(root);
    if (!await rootDir.exists()) await rootDir.create(recursive: true);

    final arch = _alpineArch();
    final url = 'https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/$arch/'
        'alpine-minirootfs-3.20.3-$arch.tar.gz';

    final tmpRoot = Directory(await _internalTmpDir());
    final gzPath = '${tmpRoot.path}/alpine-minirootfs.tar.gz';
    final tarPath = '${tmpRoot.path}/alpine-minirootfs.tar';

    await _silent(() => File(gzPath).delete());
    await _silent(() => File(tarPath).delete());

    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('rootfs_downloading', true);

    Future<void> cleanupPartial() async {
      await _silent(() => File(gzPath).delete());
      await _silent(() => File(tarPath).delete());
      try {
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      } catch (_) {}
      await prefs.setBool('rootfs_downloading', false);
      await prefs.setBool('alpine.installed', false);
    }

    try {
      final dio = AppHttp.dio();
      await dio.download(
        url,
        gzPath,
        cancelToken: cancelToken,
        onReceiveProgress: (received, total) {
          if (total > 0 && onProgress != null) {
            onProgress(received / total, 'Downloading Alpine');
          }
        },
      );

      onProgress?.call(0.0, 'Decompressing');
      final input = InputFileStream(gzPath);
      final output = OutputFileStream(tarPath);
      try {
        GZipDecoder().decodeStream(input, output);
      } finally {
        await input.close();
        await output.close();
      }

      await extractRootfsArchive(gzPath, tarPath, root, onProgress);

      final resolv = File('$root/etc/resolv.conf');
      await resolv.parent.create(recursive: true);
      await resolv.writeAsString('nameserver 1.1.1.1\nnameserver 8.8.8.8\n');

      await _silent(() => File(gzPath).delete());
      await _silent(() => File(tarPath).delete());
      if (!await isRootfsHealthy(root)) {
        throw StateError('Rootfs extraction failed verification');
      }
      await prefs.setBool('rootfs_downloading', false);
      await markAlpineInstalled();
    } catch (e) {
      await cleanupPartial();
      rethrow;
    }
  }

  // ── Terminal sessions ──────────────────────────────────────────────

  /// Создаёт PTY-сессию Alpine через Rust-ядро. Если движок недоступен
  /// (например, 32-битное устройство или PRoot упал), возвращает
  /// ограниченный шелл `/system/bin/sh`.
  static Future<TerminalSession> create({
    required String id,
    int cols = 80,
    int rows = 24,
  }) async {
    final session = TerminalSession._(id, cols, rows);
    try {
      await session._open(cols: cols, rows: rows);
    } catch (e) {
      await session.kill();
      if (!_isDesktop) {
        try {
          final fallback = TerminalSession._('${id}_fallback', cols, rows);
          await fallback._openUnsandboxed();
          fallback._output.add('[terminal] starting engine failed: $e\n');
          fallback._output.add(
              '[warning] using limited Android shell fallback.\n');
          return fallback;
        } catch (_) {}
      }
      rethrow;
    }
    return session;
  }

  static Future<TerminalSession> createUnsandboxed({
    required String id,
    int cols = 80,
    int rows = 24,
  }) async {
    final session = TerminalSession._(id, cols, rows);
    try {
      await session._openUnsandboxed(cols: cols, rows: rows);
    } catch (_) {
      await session.kill();
      rethrow;
    }
    return session;
  }

  /// Write data to a terminal session by ID (used by plugins).
  static Future<void> write({required String id, required String data}) async {
    if (kIsWeb) return;
    try {
      await _method.invokeMethod('write', {'id': id, 'data': data});
    } catch (_) {}
  }

  /// Kill a terminal session by ID (used by plugins).
  static Future<void> kill({required String id}) async {
    if (kIsWeb) return;
    try {
      await _method.invokeMethod('kill', {'id': id});
    } catch (_) {}
  }

  // ── Helpers ────────────────────────────────────────────────────────

  static Future<void> _silent(Future<Object?> Function() block) async {
    try {
      await block();
    } catch (_) {}
  }

  static String _alpineArch() {
    final abi = _abi();
    switch (abi) {
      case 'arm64-v8a':
        return 'aarch64';
      case 'armeabi-v7a':
        return 'armv7';
      case 'x86_64':
        return 'x86_64';
      case 'x86':
        return 'x86';
      default:
        return 'aarch64';
    }
  }

  static String _abi() {
    if (_isDesktop) return 'x86_64';
    final v = Platform.operatingSystemVersion.toLowerCase();
    if (v.contains('aarch64') || v.contains('arm64')) return 'arm64-v8a';
    if (v.contains('armv7') || v.contains('armeabi')) return 'armeabi-v7a';
    if (v.contains('x86_64') || v.contains('amd64')) return 'x86_64';
    if (v.contains('i686') || v.contains('x86')) return 'x86';
    return 'arm64-v8a';
  }
}

class TerminalSession {
  final String id;
  int cols;
  int rows;
  StreamSubscription? _sub;
  bool _closed = false;
  bool _ready = false;
  final _output = StreamController<String>.broadcast();

  TerminalSession._(this.id, this.cols, this.rows);

  Stream<String> get output => _output.stream;

  /// Запускает PRoot-сессию через Rust-ядро.
  Future<void> _open({int? cols, int? rows}) async {
    if (cols != null) this.cols = cols;
    if (rows != null) this.rows = rows;
    _output.add('[terminal] starting engine…\n');
    await _subscribeEvents();
    final res = await TerminalBridge._method.invokeMethod<String>('create', {
      'id': id,
      'cols': this.cols,
      'rows': this.rows,
    });
    if (res != 'ok') {
      final msg = res ?? 'native terminal failed to start';
      throw StateError(msg.replaceFirst('[terminal] ', ''));
    }
    _ready = true;
  }

  Future<void> _openUnsandboxed({int? cols, int? rows}) async {
    if (cols != null) this.cols = cols;
    if (rows != null) this.rows = rows;
    await _subscribeEvents();
    final res = await TerminalBridge._method
        .invokeMethod<String>('createUnsandboxed', {'id': id});
    if (res != 'ok') {
      final msg = res ?? 'system shell failed to start';
      throw StateError(msg.replaceFirst('[terminal] ', ''));
    }
    _ready = true;
  }

  Future<void> _subscribeEvents() async {
    await _sub?.cancel();
    _sub = TerminalBridge._events.receiveBroadcastStream({'id': id}).listen(
      (event) {
        if (event is String && !_output.isClosed) _output.add(event);
      },
      onError: (e) {
        if (!_output.isClosed) _output.add('\n[stream error] $e\n');
      },
      onDone: () {
        if (!_output.isClosed) _output.add('\n[session ended]\n');
      },
    );
  }

  Future<void> write(String data) async {
    await TerminalBridge.write(id: id, data: data);
  }

  Future<void> writeLine(String line) => write('$line\n');

  Future<void> resize(int c, int r) async {
    cols = c;
    rows = r;
    if (kIsWeb || !_ready) return;
    try {
      await TerminalBridge._method
          .invokeMethod('resize', {'id': id, 'cols': c, 'rows': r});
    } catch (_) {}
  }

  Future<void> kill() async {
    _closed = true;
    _ready = false;
    runCatching(() => _sub?.cancel());
    _sub = null;
    await TerminalBridge.kill(id: id);
    if (!_output.isClosed) await _output.close();
  }
}

T? runCatching<T>(T Function() block) {
  try {
    return block();
  } catch (_) {
    return null;
  }
}
