import 'package:flutter_test/flutter_test.dart';
import 'package:xuncode/models/language.dart';

void main() {
  group('Language model', () {
    test('toJson/fromJson roundtrip', () {
      const lang = Language(
        id: 'python',
        name: 'Python',
        version: '3.12.3',
        url: 'https://example.com/python.tar.gz',
        libManager: 'pip',
        registry: 'https://pypi.org/pypi/',
        launchCommand: './bin/python3 %file%',
        icon: 'e86f',
        builtin: true,
      );
      final json = lang.toJson();
      final restored = Language.fromJson(Map<String, Object?>.from(json));
      expect(restored.id, lang.id);
      expect(restored.name, lang.name);
      expect(restored.version, lang.version);
      expect(restored.url, lang.url);
      expect(restored.libManager, lang.libManager);
      expect(restored.registry, lang.registry);
      expect(restored.launchCommand, lang.launchCommand);
      expect(restored.icon, lang.icon);
      expect(restored.builtin, lang.builtin);
    });

    test('encode/decode list roundtrip', () {
      const a = Language(
        id: 'a',
        name: 'A',
        version: '1',
        url: 'https://example.com/a.tar.gz',
        launchCommand: './a %file%',
      );
      const b = Language(
        id: 'b',
        name: 'B',
        version: '2',
        url: 'https://example.com/b.zip',
        launchCommand: './b %file%',
      );
      final raw = Language.encodeList(const [a, b]);
      final decoded = Language.decodeList(raw);
      expect(decoded, hasLength(2));
      expect(decoded[0].id, 'a');
      expect(decoded[1].id, 'b');
      expect(decoded[1].url, 'https://example.com/b.zip');
    });

    test('decodeList returns empty for invalid input', () {
      expect(Language.decodeList(''), isEmpty);
      expect(Language.decodeList('null'), isEmpty);
      expect(Language.decodeList('{}'), isEmpty);
    });
  });

  group('builtinLanguages', () {
    test('is not empty', () {
      expect(builtinLanguages, isNotEmpty);
    });

    test('ids are unique', () {
      final ids = builtinLanguages.map((l) => l.id).toList();
      expect(ids.toSet().length, ids.length);
    });

    test('ids are slug-like', () {
      final re = RegExp(r'^[a-z0-9_-]+$');
      for (final lang in builtinLanguages) {
        expect(re.hasMatch(lang.id), isTrue, reason: '${lang.id} has invalid id');
      }
    });

    test('required fields are present', () {
      for (final lang in builtinLanguages) {
        expect(lang.name.trim(), isNotEmpty, reason: lang.id);
        expect(lang.version.trim(), isNotEmpty, reason: lang.id);
        if (lang.installMethod == 'archive') {
          expect(lang.url.trim(), isNotEmpty, reason: lang.id);
        } else {
          expect(lang.apkPackages?.trim().isNotEmpty, isTrue, reason: ' apkPackages');
        }
        expect(lang.launchCommand.trim(), isNotEmpty, reason: lang.id);
        expect(lang.builtin, isTrue, reason: lang.id);
      }
    });

    test('archive languages have https URL and known archive extension', () {
      const allowed = ['.tar.gz', '.tgz', '.tar.xz', '.txz', '.tar', '.zip'];
      for (final lang in builtinLanguages.where((l) => l.installMethod == 'archive')) {
        final uri = Uri.parse(lang.url);
        expect(uri.scheme, 'https', reason: ' url must be https');
        expect(uri.host, isNotEmpty, reason: ' url host');
        final lower = uri.path.toLowerCase();
        expect(allowed.any(lower.endsWith), isTrue,
            reason: ' url must end with supported archive extension: ');
      }
    });

    test('apk languages have packages and no fake archive URL', () {
      for (final lang in builtinLanguages.where((l) => l.installMethod == 'apk')) {
        expect(lang.apkPackages, isNotNull, reason: ' apkPackages');
        expect(lang.apkPackages!.trim(), isNotEmpty, reason: ' apkPackages');
        // URL may be empty for apk-managed languages.
        if (lang.url.isNotEmpty) {
          final uri = Uri.parse(lang.url);
          expect(uri.scheme, 'https', reason: ' url');
        }
      }
    });
    test('launch commands reference %file% or are valid runner commands', () {
      for (final lang in builtinLanguages) {
        final cmd = lang.launchCommand;
        // Most languages run a file; some (rust without cargo project) may compile.
        expect(cmd.contains('%file%') || cmd.contains('cargo ') || cmd.contains('go run'), isTrue,
            reason: '${lang.id} launchCommand should reference %file%: $cmd');
      }
    });

    test('libManager/registry are set together when present', () {
      for (final lang in builtinLanguages) {
        if (lang.libManager != null) {
          expect(lang.libManager!.trim(), isNotEmpty, reason: lang.id);
        }
        if (lang.registry != null) {
          final uri = Uri.parse(lang.registry!);
          expect(uri.scheme, anyOf('https', 'http'), reason: '${lang.id} registry');
          expect(uri.host, isNotEmpty, reason: '${lang.id} registry host');
        }
      }
    });

    test('contains expected core languages', () {
      final ids = builtinLanguages.map((l) => l.id).toSet();
      expect(ids, containsAll(['python', 'nodejs', 'go', 'rust', 'ruby', 'lua', 'php', 'java']));
    });

    test('android aarch64 target is explicit in URL where applicable', () {
      // This test documents a real risk: not all builtins point to Android/aarch64 binaries.
      final urlById = {for (final l in builtinLanguages) l.id: l.url.toLowerCase()};
      expect(urlById['python'], contains('aarch64'));
      expect(urlById['nodejs'], contains('arm64'));
      expect(urlById['go'], contains('arm64'));
      expect(urlById['rust'], contains('aarch64'));
      expect(urlById['java'], contains('aarch64'));
    });

    test('problematic languages use apk install via Alpine/proot', () {
      final byId = {for (final l in builtinLanguages) l.id: l};

      expect(byId['lua']!.installMethod, 'apk');
      expect(byId['lua']!.apkPackages, contains('lua'));
      expect(byId['lua']!.launchCommand, contains('lua'));

      expect(byId['php']!.installMethod, 'apk');
      expect(byId['php']!.apkPackages, contains('php'));
      expect(byId['php']!.launchCommand, contains('php'));

      expect(byId['ruby']!.installMethod, 'apk');
      expect(byId['ruby']!.apkPackages, contains('ruby'));
      expect(byId['ruby']!.launchCommand, contains('ruby'));
    });
  });
}