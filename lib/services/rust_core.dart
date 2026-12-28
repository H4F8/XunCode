import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Ошибка выполнения операции в нативном Rust-ядре (`libxuncode_core.so`).
class RustCoreException implements Exception {
  final String message;
  const RustCoreException(this.message);

  @override
  String toString() => 'RustCoreException: $message';
}

/// Мост к Rust-ядру для файловых операций, поиска по workspace и распаковки
/// архивов. Недоступен вне Android (тесты/desktop) — вызывающий код в этом
/// случае использует Dart-fallback.
class RustCore {
  static const MethodChannel _channel =
      MethodChannel('com.xunkal1.xuncode/core');

  static bool get isAvailable => !kIsWeb && Platform.isAndroid;

  static Future<dynamic> _invoke(
    String method,
    Map<String, dynamic> args,
  ) async {
    final raw = await _channel.invokeMethod<String>('invoke', {
      'method': method,
      'args': jsonEncode(args),
    });
    if (raw == null || raw.isEmpty) {
      throw const RustCoreException('empty native response');
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      throw const RustCoreException('invalid native response');
    }
    if (decoded['ok'] == true) return decoded['result'];
    throw RustCoreException(
      decoded['error']?.toString() ?? 'unknown native error',
    );
  }

  static Future<String?> readFile(String path) async {
    final result = await _invoke('fs.readFile', {'path': path});
    return result is String ? result : null;
  }

  static Future<void> writeFile(
    String path,
    String data, {
    bool append = false,
  }) async {
    await _invoke('fs.writeFile', {
      'path': path,
      'data': data,
      'append': append,
    });
  }

  static Future<bool> delete(String path, {bool recursive = true}) async {
    final result = await _invoke('fs.delete', {
      'path': path,
      'recursive': recursive,
    });
    return result == true;
  }

  static Future<bool> deleteFile(String path) async {
    final result = await _invoke('fs.deleteFile', {'path': path});
    return result == true;
  }

  static Future<bool> deleteDir(String path) async {
    final result = await _invoke('fs.deleteDir', {'path': path});
    return result == true;
  }

  static Future<bool> createDir(String path) async {
    final result = await _invoke('fs.createDir', {'path': path});
    return result == true;
  }

  static Future<bool> exists(String path) async {
    final result = await _invoke('fs.exists', {'path': path});
    return result == true;
  }

  static Future<List<Map<String, Object>>> listDir(String path) async {
    final result = await _invoke('fs.listDir', {'path': path});
    if (result is! List) return [];
    return result.whereType<Map>().map((entry) {
      return <String, Object>{
        'name': (entry['name'] ?? '').toString(),
        'path': (entry['path'] ?? '').toString(),
        'isDir': entry['isDir'] == true,
      };
    }).toList(growable: false);
  }

  static Future<bool> copy(String from, String to) async {
    final result = await _invoke('fs.copy', {'from': from, 'to': to});
    return result == true;
  }

  static Future<bool> move(String from, String to) async {
    final result = await _invoke('fs.move', {'from': from, 'to': to});
    return result == true;
  }

  static Future<Map<String, Object>?> stat(String path) async {
    final result = await _invoke('fs.stat', {'path': path});
    if (result is! Map) return null;
    int millis(dynamic value) => value is num ? value.toInt() : 0;
    return <String, Object>{
      'size': millis(result['size']),
      'modified':
          DateTime.fromMillisecondsSinceEpoch(millis(result['modifiedMs']))
              .toIso8601String(),
      'created':
          DateTime.fromMillisecondsSinceEpoch(millis(result['createdMs']))
              .toIso8601String(),
      'isFile': result['isFile'] == true,
      'isDir': result['isDir'] == true,
    };
  }

  static Future<List<String>> findFiles(
    String root,
    String pattern, {
    int limit = 1000,
  }) async {
    final result = await _invoke('workspace.findFiles', {
      'root': root,
      'pattern': pattern,
      'limit': limit,
    });
    if (result is! List) return [];
    return result.map((e) => e.toString()).toList(growable: false);
  }

  static Future<int> extractArchive(String archivePath, String outDir) async {
    final result = await _invoke('archive.extract', {
      'path': archivePath,
      'outDir': outDir,
    });
    if (result is int) return result;
    return int.tryParse('$result') ?? 0;
  }

  /// Starts the native loopback SOCKS5->HTTP relay and returns its local port.
  static Future<int> startProxy(
    String host,
    int port, {
    String username = '',
    String password = '',
  }) async {
    final result = await _invoke('proxy.start', {
      'host': host,
      'port': port,
      'username': username,
      'password': password,
    });
    if (result is int) return result;
    return int.tryParse('$result') ?? 0;
  }

  static Future<bool> stopProxy() async {
    final result = await _invoke('proxy.stop', <String, dynamic>{});
    return result == true;
  }

  static Future<int> proxyPort() async {
    final result = await _invoke('proxy.status', <String, dynamic>{});
    if (result is Map && result['port'] is num) {
      return (result['port'] as num).toInt();
    }
    return 0;
  }

  static Map<String, dynamic> _asMap(dynamic result, String method) {
    if (result is Map) return Map<String, dynamic>.from(result);
    throw RustCoreException('invalid response for $method');
  }

  static Future<List<Map<String, dynamic>>> gitListRepos(
    String token, {
    Map<String, dynamic>? proxy,
  }) async {
    final result = await _invoke('git.listRepos', {
      'token': token,
      'proxy': proxy,
    });
    if (result is! List) return const [];
    return result.whereType<Map>().map((e) {
      final m = Map<String, dynamic>.from(e);
      return <String, dynamic>{
        'fullName': (m['fullName'] ?? '').toString(),
        'defaultBranch': (m['defaultBranch'] ?? 'main').toString(),
        'isPrivate': m['isPrivate'] == true,
      };
    }).toList(growable: false);
  }

  static Future<Map<String, dynamic>> gitCheckStatus({
    required String token,
    required String owner,
    required String repo,
    String? branch,
    required String localPath,
    Map<String, dynamic>? proxy,
  }) async {
    final result = await _invoke('git.status', {
      'token': token,
      'owner': owner,
      'repo': repo,
      'branch': branch,
      'localPath': localPath,
      'proxy': proxy,
    });
    return _asMap(result, 'git.status');
  }

  static Future<Map<String, dynamic>> gitPull({
    required String token,
    required String owner,
    required String repo,
    String? branch,
    required String localPath,
    Map<String, dynamic>? proxy,
  }) async {
    final result = await _invoke('git.pull', {
      'token': token,
      'owner': owner,
      'repo': repo,
      'branch': branch,
      'localPath': localPath,
      'proxy': proxy,
    });
    return _asMap(result, 'git.pull');
  }

  static Future<String> gitPush({
    required String token,
    required String owner,
    required String repo,
    String? branch,
    required String localPath,
    required String message,
    Map<String, dynamic>? proxy,
  }) async {
    final result = await _invoke('git.push', {
      'token': token,
      'owner': owner,
      'repo': repo,
      'branch': branch,
      'localPath': localPath,
      'message': message,
      'proxy': proxy,
    });
    return result?.toString() ?? '';
  }

  // -- Embedded plugin runtime (Android native engine) ----------------------
  static Future<void> pluginLoad(String pluginId, String code) async {
    await _invoke('plugin.load', {'pluginId': pluginId, 'code': code});
  }

  static Future<void> pluginDispose(String pluginId) async {
    await _invoke('plugin.dispose', {'pluginId': pluginId});
  }

  static Future<Map<String, dynamic>> pluginPoll(String pluginId) async {
    final result = await _invoke('plugin.poll', {'pluginId': pluginId});
    return _asMap(result, 'plugin.poll');
  }

  static Future<void> pluginRespond({
    required String pluginId,
    required int callId,
    required bool ok,
    Object? value,
    String? error,
  }) async {
    await _invoke('plugin.respond', {
      'pluginId': pluginId,
      'callId': callId,
      'ok': ok,
      'value': value,
      'error': error,
    });
  }

  static Future<void> pluginFireHook(
    String pluginId,
    String name,
    Object? payload,
  ) async {
    await _invoke('plugin.fireHook', {
      'pluginId': pluginId,
      'name': name,
      'payload': payload,
    });
  }

  static Future<void> pluginRunCommand(String pluginId, String commandId) async {
    await _invoke('plugin.runCommand', {
      'pluginId': pluginId,
      'commandId': commandId,
    });
  }
}
