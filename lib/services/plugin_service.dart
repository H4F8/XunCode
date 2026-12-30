import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/plugin.dart';
import 'file_service.dart';
import 'http_client.dart';
import 'review_service.dart';
import 'rust_core.dart';

class PluginService {
  static const _apiBase = 'https://xuncode-market.vercel.app';
  static const _installedKey = 'installed_plugins_v2';
  static const _permsKey = 'plugin_permissions';

  /// Returns the set of permissions the user has granted for a plugin.
  static Future<Set<String>> getGrantedPermissions(String pluginId) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('$_permsKey:$pluginId');
    if (raw == null || raw.isEmpty) return {};
    try {
      final list = jsonDecode(raw);
      if (list is List) return list.map((e) => e.toString()).toSet();
    } catch (_) {}
    return {};
  }

  /// Grant a permission to a plugin (user-approved).
  static Future<void> grantPermission(String pluginId, String permission) async {
    final granted = await getGrantedPermissions(pluginId);
    granted.add(permission);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_permsKey:$pluginId', jsonEncode(granted.toList()));
  }

  /// Revoke a permission.
  static Future<void> revokePermission(String pluginId, String permission) async {
    final granted = await getGrantedPermissions(pluginId);
    granted.remove(permission);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_permsKey:$pluginId', jsonEncode(granted.toList()));
  }

  /// Check if a plugin has a specific permission granted.
  static Future<bool> hasPermission(String pluginId, String permission) async {
    final granted = await getGrantedPermissions(pluginId);
    return granted.contains(permission);
  }

  /// Returns permissions declared in plugin.json that haven't been granted yet.
  static Future<List<String>> getPendingPermissions(InstalledPlugin plugin) async {
    final granted = await getGrantedPermissions(plugin.id);
    return plugin.permissions.where((p) => !granted.contains(p)).toList();
  }

  // In-memory marketplace cache. The list endpoint is small and rarely changes,
  // so we hold the result for a short window so navigating in/out of the
  // marketplace screen doesn't refetch on every entry.
  static const _marketTtl = Duration(minutes: 2);
  static List<Plugin>? _marketCache;
  static DateTime? _marketCacheAt;

  static Future<Directory> _pluginsDir() async {
    await FileService.ensureLayout();
    final dir = Directory(FileService.pluginsDir);
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<Directory> _tmpDir() async {
    await FileService.ensureLayout();
    final dir = Directory(FileService.tmpDir);
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<List<Plugin>> fetchMarketplace({String? query, bool forceRefresh = false}) async {
    final cached = _marketCache;
    final cachedAt = _marketCacheAt;
    if (!forceRefresh && cached != null && cachedAt != null &&
        DateTime.now().difference(cachedAt) < _marketTtl) {
      return _filterPlugins(cached, query);
    }
    try {
      final uri = Uri.parse('$_apiBase/api/plugins/list');
      final client = AppHttp.client();
      final http.Response res;
      try {
        res = await client.get(uri).timeout(const Duration(seconds: 15));
      } finally {
        client.close();
      }
      if (res.statusCode != 200) return cached != null ? _filterPlugins(cached, query) : [];
      final body = jsonDecode(res.body);
      if (body is! List) return [];
      final list = body
          .whereType<Map>()
          .map((e) => Plugin.fromJson(Map<String, dynamic>.from(e)))
          .toList();
      _marketCache = list;
      _marketCacheAt = DateTime.now();
      return _filterPlugins(list, query);
    } catch (_) {
      return cached != null ? _filterPlugins(cached, query) : [];
    }
  }

  static List<Plugin> _filterPlugins(List<Plugin> source, String? query) {
    if (query == null || query.trim().isEmpty) return source;
    final q = query.toLowerCase().trim();
    return source.where((p) =>
        p.name.toLowerCase().contains(q) ||
        p.description.toLowerCase().contains(q) ||
        p.tags.any((t) => t.toLowerCase().contains(q))).toList();
  }

  static void invalidateMarketplaceCache() {
    _marketCache = null;
    _marketCacheAt = null;
  }

  static Future<Plugin?> fetchInfo(String id) async {
    try {
      final uri = Uri.parse('$_apiBase/api/plugins/info?id=$id');
      final client = AppHttp.client();
      final http.Response res;
      try {
        res = await client.get(uri).timeout(const Duration(seconds: 15));
      } finally {
        client.close();
      }
      if (res.statusCode != 200) return null;
      final body = jsonDecode(res.body);
      if (body is! Map) return null;
      return Plugin.fromJson(Map<String, dynamic>.from(body));
    } catch (_) {
      return null;
    }
  }

  static String _fallbackPluginId(Directory dir) {
    final segs = dir.uri.pathSegments.where((s) => s.isNotEmpty).toList();
    final raw = segs.isNotEmpty ? segs.last : 'plugin';
    final cleaned = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '-');
    return cleaned.isEmpty ? 'plugin' : cleaned.toLowerCase();
  }

  static Future<InstalledPlugin> installFromLocalFolder(String folderPath) async {
    final src = Directory(folderPath);
    if (!await src.exists()) {
      throw Exception('folder does not exist');
    }
    final manifestFile = File('${src.path}/plugin.json');
    if (!await manifestFile.exists()) {
      throw Exception('plugin.json not found in selected folder');
    }
    final manifest = jsonDecode(await manifestFile.readAsString());
    if (manifest is! Map) {
      throw Exception('plugin.json must be an object');
    }
    final rawId = manifest['id']?.toString();
    final id = (rawId == null || rawId.isEmpty) ? _fallbackPluginId(src) : rawId;
    final version = manifest['version']?.toString() ?? '1.0.0';
    final mainName = manifest['main']?.toString() ?? 'main.js';
    final mainFile = File('${src.path}/$mainName');
    if (!await mainFile.exists()) {
      throw Exception('main file "$mainName" not found');
    }

    final pluginsBase = await _pluginsDir();
    final dest = Directory('${pluginsBase.path}/$id');
    if (await dest.exists()) await dest.delete(recursive: true);
    await dest.create(recursive: true);

    await for (final entity in src.list(recursive: true, followLinks: false)) {
      final rel = entity.path.substring(src.path.length);
      if (rel.isEmpty) continue;
      final outPath = '${dest.path}$rel';
      if (entity is File) {
        final f = File(outPath);
        await f.parent.create(recursive: true);
        await f.writeAsBytes(await entity.readAsBytes());
      } else if (entity is Directory) {
        await Directory(outPath).create(recursive: true);
      }
    }

    final installed = InstalledPlugin(
      id: id,
      version: version,
      localPath: dest.path,
      githubUrl: 'local://${src.path}',
      manifest: Map<String, dynamic>.from(manifest),
    );
    await _saveInstalled(installed);
    invalidateMarketplaceCache();
    return installed;
  }

  static Future<Plugin?> findMarketplacePluginById(String id) async {
    final list = await fetchMarketplace();
    for (final p in list) {
      if (p.id == id) return p;
    }
    return null;
  }

  static Future<InstalledPlugin?> getInstalled(String id) async {
    final list = await listInstalled();
    for (final p in list) {
      if (p.id == id) return p;
    }
    return null;
  }

  static Future<List<String>> dependentsOf(String id) async {
    final list = await listInstalled();
    final out = <String>[];
    for (final p in list) {
      if (p.id == id) continue;
      if (p.dependencies.contains(id)) out.add(p.id);
    }
    return out;
  }

  static Future<InstalledPlugin> installPluginById(String id, {Set<String>? seen, String constraint = '*'}) async {
    final existing = await getInstalled(id);
    if (existing != null) {
      if (!versionSatisfies(existing.version, constraint)) {
        final plugin = await findMarketplacePluginById(id);
        if (plugin != null && versionSatisfies(plugin.version, constraint)) {
          return installFromGithub(plugin.githubUrl, seen: seen);
        }
        throw Exception('Installed dependency $id ${existing.version} does not satisfy $constraint');
      }
      return existing;
    }
    final plugin = await findMarketplacePluginById(id);
    if (plugin == null) {
      throw Exception('Dependency plugin not found in marketplace: $id');
    }
    if (!versionSatisfies(plugin.version, constraint)) {
      throw Exception('Dependency $id version ${plugin.version} does not satisfy $constraint');
    }
    return installFromGithub(plugin.githubUrl, seen: seen);
  }

  static List<int> _parseSemver(String v) {
    final clean = v.trim().replaceFirst(RegExp(r'^[vV]'), '').split('-').first.split('+').first;
    final parts = clean.split('.');
    int p(int i) => i < parts.length ? int.tryParse(parts[i].replaceAll(RegExp(r'[^0-9]'), '')) ?? 0 : 0;
    return [p(0), p(1), p(2)];
  }

  static int _cmpSemver(String a, String b) {
    final aa = _parseSemver(a);
    final bb = _parseSemver(b);
    for (var i = 0; i < 3; i++) {
      if (aa[i] != bb[i]) return aa[i].compareTo(bb[i]);
    }
    return 0;
  }

  static bool versionSatisfies(String version, String constraint) {
    final c = constraint.trim();
    if (c.isEmpty || c == '*' || c == 'latest') return true;
    if (c.startsWith('^')) {
      final base = c.substring(1).trim();
      final b = _parseSemver(base);
      final v = _parseSemver(version);
      if (_cmpSemver(version, base) < 0) return false;
      if (b[0] > 0) return v[0] == b[0];
      if (b[1] > 0) return v[0] == 0 && v[1] == b[1];
      return v[0] == 0 && v[1] == 0 && v[2] == b[2];
    }
    if (c.startsWith('>=')) return _cmpSemver(version, c.substring(2).trim()) >= 0;
    if (c.startsWith('<=')) return _cmpSemver(version, c.substring(2).trim()) <= 0;
    if (c.startsWith('>')) return _cmpSemver(version, c.substring(1).trim()) > 0;
    if (c.startsWith('<')) return _cmpSemver(version, c.substring(1).trim()) < 0;
    if (c.startsWith('=')) return _cmpSemver(version, c.substring(1).trim()) == 0;
    return _cmpSemver(version, c) == 0;
  }

  static Future<void> installDependenciesFor(InstalledPlugin p, {Set<String>? seen}) async {
    final constraints = p.dependencyConstraints;
    if (constraints.isEmpty) return;
    final stack = seen ?? <String>{};
    for (final entry in constraints.entries) {
      final depId = entry.key;
      final constraint = entry.value;
      if (depId == p.id) continue;
      final installed = await getInstalled(depId);
      if (installed != null) {
        if (!versionSatisfies(installed.version, constraint)) {
          // Try to update dependency from marketplace.
          final market = await findMarketplacePluginById(depId);
          if (market != null && versionSatisfies(market.version, constraint)) {
            await installFromGithub(market.githubUrl, seen: stack);
          } else {
            throw Exception('Dependency $depId version ${installed.version} does not satisfy $constraint');
          }
        }
        final refreshed = await getInstalled(depId);
        if (refreshed != null) {
          await installDependenciesFor(refreshed, seen: stack);
        }
        continue;
      }
      if (stack.contains(depId)) {
        throw Exception('Circular plugin dependency: $depId');
      }
      stack.add(depId);
      try {
        final dep = await installPluginById(depId, seen: stack, constraint: constraint);
        await installDependenciesFor(dep, seen: stack);
      } finally {
        stack.remove(depId);
      }
    }
  }

  static Future<InstalledPlugin> installFromGithub(String githubUrl, {Set<String>? seen}) async {    final cleaned = _cleanGithubUrl(githubUrl);
    final tmpDir = await _tmpDir();
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final zipFile = File('${tmpDir.path}/plugin-$stamp.zip');

    Uint8List? bytes;
    Object? lastError;
    for (final branch in const ['main', 'master']) {
      final url = '$cleaned/archive/refs/heads/$branch.zip';
      try {
        final client = AppHttp.client();
        final http.Response res;
        try {
          res = await client.get(Uri.parse(url)).timeout(const Duration(seconds: 60));
        } finally {
          client.close();
        }
        if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
          bytes = res.bodyBytes;
          break;
        }
        lastError = 'HTTP ${res.statusCode} on $branch branch';
      } catch (e) {
        lastError = e;
      }
    }
    if (bytes == null) {
      throw Exception('Failed to download plugin: $lastError');
    }

    await zipFile.writeAsBytes(bytes, flush: true);
    final extractDir = Directory('${tmpDir.path}/plugin-extract-$stamp');
    if (await extractDir.exists()) await extractDir.delete(recursive: true);
    await extractDir.create(recursive: true);

    var extractedByRust = false;
    if (RustCore.isAvailable) {
      try {
        await RustCore.extractArchive(zipFile.path, extractDir.path);
        extractedByRust = true;
      } catch (_) {
        extractedByRust = false;
      }
    }
    if (!extractedByRust) {
      final archive = ZipDecoder().decodeBytes(bytes);
      for (final entry in archive) {
        final outPath = '${extractDir.path}/${entry.name}';
        if (entry.isFile) {
          final f = File(outPath);
          await f.parent.create(recursive: true);
          await f.writeAsBytes(entry.content as List<int>, flush: false);
        } else {
          await Directory(outPath).create(recursive: true);
        }
      }
    }

    final inner = await _findPluginRoot(extractDir);
    if (inner == null) {
      await zipFile.delete().catchError((_) => zipFile);
      await extractDir.delete(recursive: true).catchError((_) => extractDir);
      throw Exception('plugin.json not found in repository');
    }

    final manifestFile = File('${inner.path}/plugin.json');
    final manifest = jsonDecode(await manifestFile.readAsString());
    if (manifest is! Map) {
      throw Exception('plugin.json must be an object');
    }
    final rawId = manifest['id']?.toString();
    final id = (rawId == null || rawId.isEmpty) ? _fallbackPluginId(inner) : rawId;
    final version = manifest['version']?.toString() ?? '1.0.0';
    final mainName = manifest['main']?.toString() ?? 'main.js';
    final mainFile = File('${inner.path}/$mainName');
    if (!await mainFile.exists()) {
      throw Exception('main file "$mainName" not found');
    }

    final pluginsBase = await _pluginsDir();
    final dest = Directory('${pluginsBase.path}/$id');
    if (await dest.exists()) await dest.delete(recursive: true);
    await dest.create(recursive: true);

    await for (final entity in inner.list(recursive: true, followLinks: false)) {
      final rel = entity.path.substring(inner.path.length);
      if (rel.isEmpty) continue;
      final outPath = '${dest.path}$rel';
      if (entity is File) {
        final f = File(outPath);
        await f.parent.create(recursive: true);
        await f.writeAsBytes(await entity.readAsBytes());
      } else if (entity is Directory) {
        await Directory(outPath).create(recursive: true);
      }
    }

    await zipFile.delete().catchError((_) => zipFile);
    await extractDir.delete(recursive: true).catchError((_) => extractDir);

    final installed = InstalledPlugin(
      id: id,
      version: version,
      localPath: dest.path,
      githubUrl: cleaned,
      manifest: Map<String, dynamic>.from(manifest),
    );

    final stack = seen ?? <String>{};
    if (stack.contains(id)) {
      await _saveInstalled(installed);
      invalidateMarketplaceCache();
      unawaited(_reportDownload(id));
      return installed;
    }
    stack.add(id);
    await _saveInstalled(installed);
    try {
      await installDependenciesFor(installed, seen: stack);
    } finally {
      stack.remove(id);
    }
    invalidateMarketplaceCache();
    unawaited(_reportDownload(id));
    return installed;
  }

  static Future<void> _reportDownload(String pluginId) async {
    try {
      final token = await ReviewService.getUserToken();
      final client = AppHttp.client();
      try {
        await client
            .post(
              Uri.parse('$_apiBase/api/plugins/download'),
              headers: {'content-type': 'application/json'},
              body: jsonEncode({'pluginId': pluginId, 'userToken': token}),
            )
            .timeout(const Duration(seconds: 10));
      } finally {
        client.close();
      }
    } catch (_) {
      // Best-effort: a missed counter increment is not worth surfacing.
    }
  }

  static Future<void> uninstall(String id, {bool force = false}) async {
    final dependents = await dependentsOf(id);
    if (!force && dependents.isNotEmpty) {
      throw Exception('?????? ???????: ?? ????? ??????? ??????? ${dependents.join(', ')}');
    }
    final list = await listInstalled();
    final filtered = list.where((p) => p.id != id).toList();
    await _writeAll(filtered);
    final pluginsBase = await _pluginsDir();
    final dir = Directory('${pluginsBase.path}/$id');
    if (await dir.exists()) await dir.delete(recursive: true);
    invalidateMarketplaceCache();
  }

  static Future<List<InstalledPlugin>> listInstalled() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_installedKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final parsed = jsonDecode(raw);
      if (parsed is! List) return [];
      return parsed
          .whereType<Map>()
          .map((e) => InstalledPlugin.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } catch (_) {
      return [];
    }
  }

  static Future<bool> isInstalled(String id) async {
    final list = await listInstalled();
    return list.any((p) => p.id == id);
  }

  static Future<String> readPluginCode(InstalledPlugin p) async {
    final f = File('${p.localPath}/${p.mainFile}');
    return f.readAsString();
  }

  static Future<Map<String, dynamic>?> readPluginCodeById(String id) async {
    final list = await listInstalled();
    final matches = list.where((p) => p.id == id).toList();
    if (matches.isEmpty) return null;
    final p = matches.first;
    final code = await readPluginCode(p);
    return {
      'id': p.id,
      'code': code,
      'manifest': p.manifest,
    };
  }

  static Future<void> _saveInstalled(InstalledPlugin p) async {
    final list = await listInstalled();
    list.removeWhere((e) => e.id == p.id);
    list.add(p);
    await _writeAll(list);
  }

  static Future<void> _writeAll(List<InstalledPlugin> list) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _installedKey,
      jsonEncode(list.map((e) => e.toJson()).toList()),
    );
  }

  static String _cleanGithubUrl(String url) {
    var u = url.trim();
    if (u.endsWith('.git')) u = u.substring(0, u.length - 4);
    if (u.endsWith('/')) u = u.substring(0, u.length - 1);
    return u;
  }

  static Future<Directory?> _findPluginRoot(Directory extractDir) async {
    final direct = File('${extractDir.path}/plugin.json');
    if (await direct.exists()) return extractDir;
    await for (final entity in extractDir.list()) {
      if (entity is Directory) {
        final f = File('${entity.path}/plugin.json');
        if (await f.exists()) return entity;
      }
    }
    return null;
  }
}
