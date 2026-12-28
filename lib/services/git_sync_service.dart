import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

import 'github_oauth_service.dart';
import 'http_client.dart';
import 'rust_core.dart';

/// Ошибка Git-синхронизации с человекочитаемым описанием.
class GitSyncException implements Exception {
  final String message;
  final int? statusCode;
  GitSyncException(this.message, {this.statusCode});

  @override
  String toString() => message;
}

class GitRepoSummary {
  final String fullName;
  final String defaultBranch;
  final bool isPrivate;
  const GitRepoSummary({
    required this.fullName,
    required this.defaultBranch,
    required this.isPrivate,
  });

  String get owner => fullName.split('/').first;
  String get name => fullName.split('/').last;
}

class GitSyncStatus {
  final String branch;
  final String? headSha;
  final String? treeSha;
  final bool remoteEmpty;
  final List<String> added;
  final List<String> modified;
  final List<String> deleted;
  final int unchanged;
  final int skipped;

  const GitSyncStatus({
    required this.branch,
    required this.headSha,
    required this.treeSha,
    required this.remoteEmpty,
    required this.added,
    required this.modified,
    required this.deleted,
    required this.unchanged,
    required this.skipped,
  });

  bool get hasChanges =>
      added.isNotEmpty || modified.isNotEmpty || deleted.isNotEmpty;
  int get changeCount => added.length + modified.length + deleted.length;

  factory GitSyncStatus.fromMap(Map<String, dynamic> m) {
    List<String> strings(dynamic v) =>
        v is List ? v.map((e) => e.toString()).toList() : <String>[];
    int integer(dynamic v) => v is num ? v.toInt() : 0;
    return GitSyncStatus(
      branch: (m['branch'] ?? '').toString(),
      headSha: m['headSha']?.toString(),
      treeSha: m['treeSha']?.toString(),
      remoteEmpty: m['remoteEmpty'] == true,
      added: strings(m['added']),
      modified: strings(m['modified']),
      deleted: strings(m['deleted']),
      unchanged: integer(m['unchanged']),
      skipped: integer(m['skipped']),
    );
  }
}

/// Git-синхронизация проекта с репозиторием GitHub через REST API.
///
/// В приложение не встраивается libgit2/git: операции реализованы поверх
/// Git Data API GitHub (blobs / trees / commits / refs). Это лёгкий вариант
/// без нативных зависимостей:
///  * «Скачать» — зеркалирует текущее дерево ветки в локальную папку;
///  * «Отправить» — создаёт коммит из локальных изменений и двигает ветку;
///  * «Проверить» — сравнивает локальные файлы с деревом GitHub по git-blob SHA.
///
/// Токен берётся из [GithubOAuthService] (Device Flow, scope `repo`).
class GitSyncService {
  static const _api = 'https://api.github.com';
  static const _metaFileName = '.xuncode_git_sync.json';
  static const int maxFileBytes = 25 * 1024 * 1024;

  static const Set<String> _ignoredDirs = {
    '.git',
    '.dart_tool',
    '.gradle',
    '.idea',
    '.vscode',
    'node_modules',
    'build',
    '__pycache__',
    '.venv',
    'venv',
    '.next',
    'dist',
  };

  /// Разбирает `owner/repo`, `https://github.com/owner/repo(.git)` и
  /// `git@github.com:owner/repo.git`. Возвращает `null`, если не похоже.
  static ({String owner, String repo})? parseRepo(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return null;
    s = s.replaceAll(RegExp(r'\.git$', caseSensitive: false), '');
    s = s.replaceAll(RegExp(r'/+$'), '');
    String? owner;
    String? repo;
    final ssh = RegExp(r'^git@[^:]+:([^/]+)/(.+)$').firstMatch(s);
    if (ssh != null) {
      owner = ssh.group(1);
      repo = ssh.group(2);
    } else {
      final hasScheme = s.contains('://');
      final uri = Uri.tryParse(hasScheme ? s : 'https://$s');
      if (uri == null) return null;
      final segs = uri.pathSegments.where((e) => e.isNotEmpty).toList();
      if (segs.length >= 2) {
        // https://github.com/owner/repo, github.com/owner/repo, owner/repo/...
        owner = segs[0];
        repo = segs[1];
      } else if (!hasScheme && segs.length == 1 && uri.host.isNotEmpty) {
        // Короткая запись owner/repo: Uri разбирает owner как host.
        owner = uri.host;
        repo = segs[0];
      } else {
        return null;
      }
    }
    if (owner == null || repo == null) return null;
    if (!RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(owner) ||
        !RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(repo)) {
      return null;
    }
    if (repo == '.' || repo == '..') return null;
    return (owner: owner, repo: repo);
  }

  /// git blob SHA-1: `sha1("blob <len>\0" + bytes)`.
  static String blobSha(List<int> bytes) {
    final header = utf8.encode('blob ${bytes.length}\u0000');
    final digest = sha1.convert([...header, ...bytes]);
    return digest.toString();
  }

  static String _encBranch(String branch) =>
      branch.split('/').map(Uri.encodeComponent).join('/');

  static Dio _client(String token) {
    return AppHttp.dio(
      options: BaseOptions(
        baseUrl: _api,
        connectTimeout: const Duration(seconds: 30),
        receiveTimeout: const Duration(seconds: 60),
        headers: {
          'Authorization': 'Bearer $token',
          'Accept': 'application/vnd.github+json',
          'X-GitHub-Api-Version': '2022-11-28',
          'User-Agent': 'XunCode-GitSync',
        },
        validateStatus: (_) => true,
      ),
    );
  }

  static Future<String> _requireToken() async {
    final token = await GithubOAuthService.getToken();
    if (token == null || token.isEmpty) {
      throw GitSyncException('not signed in');
    }
    return token;
  }

  static Future<Map<String, dynamic>?> _proxyArgsForNative() async {
    await ProxySettings.ensureLoaded();
    final cfg = ProxySettings.current;
    if (!cfg.usable) return null;
    return {
      'type': proxyTypeWire(cfg.type),
      'host': cfg.host.trim(),
      'port': cfg.port,
      'username': cfg.username,
      'password': cfg.password,
    };
  }

  static Never _fail(int? code, dynamic data) {
    String msg = 'GitHub API error';
    if (data is Map && data['message'] != null) {
      msg = data['message'].toString();
    }
    if (code == 401) {
      msg = 'GitHub token expired or invalid — sign in again';
    } else if (code == 403) {
      msg = msg == 'GitHub API error'
          ? 'Access denied or rate limit exceeded'
          : msg;
    } else if (code == 404) {
      msg = 'Repository or branch not found (or no access)';
    }
    throw GitSyncException(msg, statusCode: code);
  }

  static dynamic _data(Response res) {
    final code = res.statusCode ?? 0;
    if (code < 200 || code >= 300) {
      _fail(code, res.data);
    }
    return res.data;
  }

  /// Список репозиториев пользователя (для выбора в UI).
  static Future<List<GitRepoSummary>> listRepos() async {
    final token = await _requireToken();
    if (RustCore.isAvailable) {
      try {
        final rows = await RustCore.gitListRepos(
          token,
          proxy: await _proxyArgsForNative(),
        );
        return rows
            .map((e) => GitRepoSummary(
                  fullName: (e['fullName'] ?? '').toString(),
                  defaultBranch: (e['defaultBranch'] ?? 'main').toString(),
                  isPrivate: e['isPrivate'] == true,
                ))
            .where((e) => e.fullName.contains('/'))
            .toList();
      } on RustCoreException catch (e) {
        throw GitSyncException(e.message);
      } catch (_) {
        // Native core unavailable - fall back to the Dart implementation.
      }
    }
    final dio = _client(token);
    try {
      final res = await dio.get(
        '/user/repos',
        queryParameters: {
          'sort': 'updated',
          'per_page': '100',
          'affiliation': 'owner,collaborator,organization_member',
        },
      );
      final data = _data(res);
      if (data is! List) return const [];
      return data
          .whereType<Map>()
          .map((e) => GitRepoSummary(
                fullName: e['full_name']?.toString() ?? '',
                defaultBranch: e['default_branch']?.toString() ?? 'main',
                isPrivate: e['private'] == true,
              ))
          .where((e) => e.fullName.contains('/'))
          .toList();
    } finally {
      dio.close();
    }
  }

  /// Загружает информацию о репозитории и ветке.
  static Future<_RemoteHead> _remoteHead(
    Dio dio,
    String owner,
    String repo, {
    String? branch,
  }) async {
    final repoRes = await dio.get('/repos/$owner/$repo');
    final repoData = _data(repoRes);
    final defaultBranch =
        (repoData is Map ? repoData['default_branch']?.toString() : null) ??
            'main';
    final targetBranch =
        (branch == null || branch.trim().isEmpty) ? defaultBranch : branch.trim();

    final refRes =
        await dio.get('/repos/$owner/$repo/git/ref/heads/${_encBranch(targetBranch)}');
    if ((refRes.statusCode ?? 0) == 404 || (refRes.statusCode ?? 0) == 409) {
      // Ветка не существует. Для пустого репозитория проверим, есть ли
      // вообще коммиты в default-ветке.
      final defRefRes = await dio
          .get('/repos/$owner/$repo/git/ref/heads/${_encBranch(defaultBranch)}');
      if ((defRefRes.statusCode ?? 0) == 404 || (defRefRes.statusCode ?? 0) == 409) {
        return _RemoteHead(
          branch: targetBranch,
          defaultBranch: defaultBranch,
          headSha: null,
          treeSha: null,
          empty: true,
        );
      }
      final defData = _data(defRefRes);
      final defSha = _shaOfRef(defData);
      if (targetBranch != defaultBranch && defSha != null) {
        // Создаём новую ветку от default-ветки.
        final createRes = await dio.post(
          '/repos/$owner/$repo/git/refs',
          data: {'ref': 'refs/heads/$targetBranch', 'sha': defSha},
        );
        if ((createRes.statusCode ?? 0) == 422) {
          // Уже создана параллельно — перечитываем.
          final again = await dio
              .get('/repos/$owner/$repo/git/ref/heads/${_encBranch(targetBranch)}');
          final againData = _data(again);
          final sha = _shaOfRef(againData) ?? defSha;
          final tree = await _treeShaForCommit(dio, owner, repo, sha);
          return _RemoteHead(
            branch: targetBranch,
            defaultBranch: defaultBranch,
            headSha: sha,
            treeSha: tree,
            empty: false,
          );
        }
        _data(createRes);
        return _RemoteHead(
          branch: targetBranch,
          defaultBranch: defaultBranch,
          headSha: defSha,
          treeSha: await _treeShaForCommit(dio, owner, repo, defSha),
          empty: false,
        );
      }
      // Пустой репозиторий.
      return _RemoteHead(
        branch: targetBranch,
        defaultBranch: defaultBranch,
        headSha: null,
        treeSha: null,
        empty: true,
      );
    }

    final refData = _data(refRes);
    final headSha = _shaOfRef(refData);
    if (headSha == null) {
      throw GitSyncException('GitHub returned no branch head');
    }
    final treeSha = await _treeShaForCommit(dio, owner, repo, headSha);
    return _RemoteHead(
      branch: targetBranch,
      defaultBranch: defaultBranch,
      headSha: headSha,
      treeSha: treeSha,
      empty: false,
    );
  }

  static String? _shaOfRef(dynamic refData) {
    if (refData is! Map) return null;
    final obj = refData['object'];
    if (obj is! Map) return null;
    return obj['sha']?.toString();
  }

  static Future<String?> _treeShaForCommit(
    Dio dio,
    String owner,
    String repo,
    String commitSha,
  ) async {
    final res = await dio.get('/repos/$owner/$repo/git/commits/$commitSha');
    final data = _data(res);
    if (data is Map) {
      return (data['tree'] as Map?)?['sha']?.toString();
    }
    return null;
  }

  static Future<Map<String, _RemoteEntry>> _remoteTree(
    Dio dio,
    String owner,
    String repo,
    String? treeSha,
  ) async {
    if (treeSha == null) return {};
    final res = await dio.get(
      '/repos/$owner/$repo/git/trees/$treeSha',
      queryParameters: {'recursive': '1'},
    );
    final data = _data(res);
    final out = <String, _RemoteEntry>{};
    if (data is Map && data['tree'] is List) {
      for (final e in (data['tree'] as List).whereType<Map>()) {
        final type = e['type']?.toString();
        final path = e['path']?.toString() ?? '';
        final sha = e['sha']?.toString() ?? '';
        final mode = e['mode']?.toString() ?? '100644';
        // Подмодули и каталоги пропускаем: синхронизируем только blobs.
        if (type != 'blob' || path.isEmpty || sha.isEmpty) continue;
        if (!_isSafeRelativePath(path)) continue;
        out[path] = _RemoteEntry(sha: sha, mode: mode);
      }
    }
    return out;
  }

  static bool _isSafeRelativePath(String path) {
    if (path.startsWith('/') || path.contains('\\')) return false;
    if (path == _metaFileName) return false;
    for (final seg in path.split('/')) {
      if (seg.isEmpty || seg == '.' || seg == '..') return false;
    }
    return true;
  }

  static Future<BlobContent> _fetchBlob(
    Dio dio,
    String owner,
    String repo,
    String sha,
  ) async {
    final res = await dio.get('/repos/$owner/$repo/git/blobs/$sha');
    final data = _data(res);
    if (data is Map && data['content'] is String) {
      final clean = (data['content'] as String).replaceAll(RegExp(r'\s'), '');
      return BlobContent(base64Decode(clean));
    }
    throw GitSyncException('Unexpected blob response');
  }

  /// Сканирует локальную папку (без игнорируемых каталогов и метаданных).
  static Future<Map<String, _LocalFile>> scanLocal(String rootPath) async {
    final root = Directory(rootPath);
    final out = <String, _LocalFile>{};
    if (!await root.exists()) return out;
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel = entity.path
          .substring(root.path.length)
          .replaceAll('\\', '/')
          .replaceAll(RegExp(r'^/+'), '');
      if (rel.isEmpty || rel == _metaFileName) continue;
      final segs = rel.split('/');
      if (segs.any(_ignoredDirs.contains)) continue;
      try {
        final stat = await entity.stat();
        if (stat.size > maxFileBytes) continue;
        final bytes = await entity.readAsBytes();
        out[rel] = _LocalFile(
          path: entity.path,
          sha: blobSha(bytes),
          size: stat.size,
        );
      } catch (_) {
        // Файл мог исчезнуть/быть недоступным — пропускаем.
      }
    }
    return out;
  }

  static Future<Map<String, String>> _readMeta(String rootPath) async {
    try {
      final f = File('$rootPath/$_metaFileName');
      if (!await f.exists()) return {};
      final decoded = jsonDecode(await f.readAsString());
      if (decoded is! Map) return {};
      final paths = decoded['paths'];
      if (paths is! Map) return {};
      return paths.map((k, v) => MapEntry(k.toString(), v.toString()));
    } catch (_) {
      return {};
    }
  }

  static Future<void> _writeMeta(
    String rootPath, {
    required String owner,
    required String repo,
    required String branch,
    required String? headSha,
    required Map<String, String> paths,
  }) async {
    try {
      final f = File('$rootPath/$_metaFileName');
      await f.writeAsString(jsonEncode({
        'repo': '$owner/$repo',
        'branch': branch,
        'headSha': headSha,
        'paths': paths,
        'syncedAt': DateTime.now().toUtc().toIso8601String(),
      }));
    } catch (_) {}
  }

  /// Сравнивает локальную папку с удалённым деревом.
  static Future<GitSyncStatus> checkStatus({
    required String repoInput,
    String? branch,
    required String localPath,
  }) async {
    final parsed = parseRepo(repoInput);
    if (parsed == null) throw GitSyncException('invalid repo');
    final token = await _requireToken();
    if (RustCore.isAvailable) {
      try {
        final map = await RustCore.gitCheckStatus(
          token: token,
          owner: parsed.owner,
          repo: parsed.repo,
          branch: branch,
          localPath: localPath,
          proxy: await _proxyArgsForNative(),
        );
        return GitSyncStatus.fromMap(map);
      } on RustCoreException catch (e) {
        throw GitSyncException(e.message);
      } catch (_) {
        // Native core unavailable - fall back to the Dart implementation.
      }
    }
    final dio = _client(token);
    try {
      final head = await _remoteHead(dio, parsed.owner, parsed.repo, branch: branch);
      final remote = await _remoteTree(dio, parsed.owner, parsed.repo, head.treeSha);
      final local = await scanLocal(localPath);
      return _diff(local, remote, head);
    } finally {
      dio.close();
    }
  }

  static GitSyncStatus _diff(
    Map<String, _LocalFile> local,
    Map<String, _RemoteEntry> remote,
    _RemoteHead head,
  ) {
    final added = <String>[];
    final modified = <String>[];
    final deleted = <String>[];
    var unchanged = 0;
    for (final entry in local.entries) {
      final r = remote[entry.key];
      if (r == null) {
        added.add(entry.key);
      } else if (r.sha != entry.value.sha) {
        modified.add(entry.key);
      } else {
        unchanged++;
      }
    }
    for (final entry in remote.entries) {
      if (!local.containsKey(entry.key)) {
        deleted.add(entry.key);
      }
    }
    added.sort();
    modified.sort();
    deleted.sort();
    return GitSyncStatus(
      branch: head.branch,
      headSha: head.headSha,
      treeSha: head.treeSha,
      remoteEmpty: head.empty,
      added: added,
      modified: modified,
      deleted: deleted,
      unchanged: unchanged,
      skipped: 0,
    );
  }

  /// Скачивает содержимое ветки GitHub в локальную папку.
  static Future<GitSyncStatus> pull({
    required String repoInput,
    String? branch,
    required String localPath,
    void Function(int done, int total)? onProgress,
  }) async {
    final parsed = parseRepo(repoInput);
    if (parsed == null) throw GitSyncException('invalid repo');
    final token = await _requireToken();
    if (RustCore.isAvailable) {
      try {
        final map = await RustCore.gitPull(
          token: token,
          owner: parsed.owner,
          repo: parsed.repo,
          branch: branch,
          localPath: localPath,
          proxy: await _proxyArgsForNative(),
        );
        onProgress?.call(1, 1);
        return GitSyncStatus.fromMap(map);
      } on RustCoreException catch (e) {
        throw GitSyncException(e.message);
      } catch (_) {
        // Native core unavailable - fall back to the Dart implementation.
      }
    }
    final dio = _client(token);
    try {
      final head = await _remoteHead(dio, parsed.owner, parsed.repo, branch: branch);
      final remote = await _remoteTree(dio, parsed.owner, parsed.repo, head.treeSha);
      final root = Directory(localPath);
      await root.create(recursive: true);
      final previousMeta = await _readMeta(localPath);

      // Удаляем ранее синхронизированные файлы, которых больше нет в ветке
      // и которые не менялись локально.
      for (final entry in previousMeta.entries) {
        if (remote.containsKey(entry.key)) continue;
        if (!_isSafeRelativePath(entry.key)) continue;
        final f = File('$localPath/${entry.key}');
        try {
          if (await f.exists()) {
            final bytes = await f.readAsBytes();
            if (blobSha(bytes) == entry.value) {
              await f.delete();
              await _pruneEmptyDirs(f.parent, root);
            }
          }
        } catch (_) {}
      }

      final localBefore = await scanLocal(localPath);
      final paths = <String, String>{};
      var done = 0;
      final total = remote.length;
      for (final entry in remote.entries) {
        final rel = entry.key;
        final r = entry.value;
        paths[rel] = r.sha;
        final local = localBefore[rel];
        if (local != null && local.sha == r.sha) {
          done++;
          onProgress?.call(done, total);
          continue;
        }
        final blob = await _fetchBlob(dio, parsed.owner, parsed.repo, r.sha);
        final file = File('$localPath/$rel');
        await file.parent.create(recursive: true);
        await file.writeAsBytes(blob.bytes, flush: false);
        done++;
        onProgress?.call(done, total);
      }
      await _writeMeta(
        localPath,
        owner: parsed.owner,
        repo: parsed.repo,
        branch: head.branch,
        headSha: head.headSha,
        paths: paths,
      );
      final localAfter = await scanLocal(localPath);
      return _diff(localAfter, remote, head);
    } finally {
      dio.close();
    }
  }

  static Future<void> _pruneEmptyDirs(Directory dir, Directory root) async {
    var cur = dir;
    while (cur.path.length > root.path.length) {
      try {
        if (!await cur.exists()) break;
        if (await cur.list().isEmpty) {
          await cur.delete();
        } else {
          break;
        }
      } catch (_) {
        break;
      }
      final parent = cur.parent;
      if (parent.path == cur.path) break;
      cur = parent;
    }
  }

  /// Создаёт коммит из локальных изменений и отправляет в ветку GitHub.
  static Future<String> push({
    required String repoInput,
    String? branch,
    required String localPath,
    String message = 'Update from XunCode',
    void Function(int done, int total)? onProgress,
  }) async {
    final parsed = parseRepo(repoInput);
    if (parsed == null) throw GitSyncException('invalid repo');
    final token = await _requireToken();
    if (RustCore.isAvailable) {
      try {
        final res = await RustCore.gitPush(
          token: token,
          owner: parsed.owner,
          repo: parsed.repo,
          branch: branch,
          localPath: localPath,
          message: message,
          proxy: await _proxyArgsForNative(),
        );
        onProgress?.call(1, 1);
        return res;
      } on RustCoreException catch (e) {
        throw GitSyncException(e.message);
      } catch (_) {
        // Native core unavailable - fall back to the Dart implementation.
      }
    }
    final dio = _client(token);
    try {
      final head = await _remoteHead(dio, parsed.owner, parsed.repo, branch: branch);
      final remote = await _remoteTree(dio, parsed.owner, parsed.repo, head.treeSha);
      final local = await scanLocal(localPath);
      final diff = _diff(local, remote, head);
      if (!diff.hasChanges) {
        // Даже без изменений обновим метаданные текущим состоянием ветки.
        await _writeMeta(
          localPath,
          owner: parsed.owner,
          repo: parsed.repo,
          branch: head.branch,
          headSha: head.headSha,
          paths: remote.map((k, v) => MapEntry(k, v.sha)),
        );
        return 'up_to_date';
      }

      final toUpload = [...diff.added, ...diff.modified];
      final treeEntries = <Map<String, dynamic>>[];
      final mergedPaths = remote.map((k, v) => MapEntry(k, v.sha));
      var done = 0;

      for (final rel in toUpload) {
        final lf = local[rel]!;
        final bytes = await File(lf.path).readAsBytes();
        // Если локальный blob уже есть в GitHub (совпадает sha) — не грузим.
        final existingShas = remote.values.map((e) => e.sha).toSet();
        String sha;
        if (existingShas.contains(lf.sha)) {
          sha = lf.sha;
        } else {
          final res = await dio.post(
            '/repos/${parsed.owner}/${parsed.repo}/git/blobs',
            data: {
              'content': base64Encode(bytes),
              'encoding': 'base64',
            },
          );
          final data = _data(res);
          sha = (data is Map ? data['sha']?.toString() : null) ?? '';
          if (sha.isEmpty) throw GitSyncException('GitHub returned no blob sha');
        }
        final mode = remote[rel]?.mode == '100755' ? '100755' : '100644';
        treeEntries.add({
          'path': rel,
          'mode': mode,
          'type': 'blob',
          'sha': sha,
        });
        mergedPaths[rel] = sha;
        done++;
        onProgress?.call(done, toUpload.length + diff.deleted.length);
      }

      for (final rel in diff.deleted) {
        // Удаление файла в Git Data API: sha = null при base_tree.
        treeEntries.add({
          'path': rel,
          'mode': remote[rel]?.mode == '100755' ? '100755' : '100644',
          'type': 'blob',
          'sha': null,
        });
        mergedPaths.remove(rel);
        done++;
        onProgress?.call(done, toUpload.length + diff.deleted.length);
      }

      final treePayload = <String, dynamic>{
        'tree': treeEntries,
        if (head.treeSha != null) 'base_tree': head.treeSha,
      };
      final treeRes = await dio.post(
        '/repos/${parsed.owner}/${parsed.repo}/git/trees',
        data: treePayload,
      );
      final treeData = _data(treeRes);
      final newTreeSha =
          (treeData is Map ? treeData['sha']?.toString() : null) ?? '';
      if (newTreeSha.isEmpty) throw GitSyncException('GitHub returned no tree sha');

      final parents = head.headSha == null ? <String>[] : [head.headSha!];
      final commitRes = await dio.post(
        '/repos/${parsed.owner}/${parsed.repo}/git/commits',
        data: {
          'message': message.trim().isEmpty ? 'Update from XunCode' : message.trim(),
          'tree': newTreeSha,
          'parents': parents,
        },
      );
      final commitData = _data(commitRes);
      final newCommitSha =
          (commitData is Map ? commitData['sha']?.toString() : null) ?? '';
      if (newCommitSha.isEmpty) {
        throw GitSyncException('GitHub returned no commit sha');
      }

      if (head.headSha == null) {
        // Первый коммит в пустом репозитории — создаём ветку.
        final refRes = await dio.post(
          '/repos/${parsed.owner}/${parsed.repo}/git/refs',
          data: {'ref': 'refs/heads/${head.branch}', 'sha': newCommitSha},
        );
        final code = refRes.statusCode ?? 0;
        if (code == 422) {
          // Ветка уже создана (например, авто-инициализация) — двигаем её.
          final patchRes = await dio.patch(
            '/repos/${parsed.owner}/${parsed.repo}/git/refs/heads/${_encBranch(head.branch)}',
            data: {'sha': newCommitSha, 'force': false},
          );
          _data(patchRes);
        } else {
          _data(refRes);
        }
      } else {
        final patchRes = await dio.patch(
          '/repos/${parsed.owner}/${parsed.repo}/git/refs/heads/${_encBranch(head.branch)}',
          data: {'sha': newCommitSha, 'force': false},
        );
        _data(patchRes);
      }

      await _writeMeta(
        localPath,
        owner: parsed.owner,
        repo: parsed.repo,
        branch: head.branch,
        headSha: newCommitSha,
        paths: mergedPaths,
      );
      return newCommitSha;
    } finally {
      dio.close();
    }
  }
}

class _RemoteHead {
  final String branch;
  final String defaultBranch;
  final String? headSha;
  final String? treeSha;
  final bool empty;
  const _RemoteHead({
    required this.branch,
    required this.defaultBranch,
    required this.headSha,
    required this.treeSha,
    required this.empty,
  });
}

class _RemoteEntry {
  final String sha;
  final String mode;
  const _RemoteEntry({required this.sha, required this.mode});
}

class _LocalFile {
  final String path;
  final String sha;
  final int size;
  const _LocalFile({required this.path, required this.sha, required this.size});
}

class BlobContent {
  final List<int> bytes;
  const BlobContent(this.bytes);
}
