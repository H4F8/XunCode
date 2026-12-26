import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xuncode/services/terminal_service.dart';

/// РЎРѕР·РґР°С‘С‚ РјРёРЅРёРјР°Р»СЊРЅС‹Р№ rootfs, РєРѕС‚РѕСЂС‹Р№ РїСЂРѕС…РѕРґРёС‚ TerminalBridge.isRootfsHealthy.
Future<Directory> createHealthyRootfs(Directory parent) async {
  final root = Directory('${parent.path}/rootfs');
  await Directory('${root.path}/bin').create(recursive: true);
  final busybox = File('${root.path}/bin/busybox');
  // РќРµРїСѓСЃС‚РѕР№ С„Р°Р№Р» вЂ” СЌРјСѓР»СЏС†РёСЏ РЅР°СЃС‚РѕСЏС‰РµРіРѕ busybox.
  await busybox.writeAsBytes(List<int>.filled(4096, 0x41));
  await Link('${root.path}/bin/sh').create('/bin/busybox');
  return root;
}

/// РЎРѕР±РёСЂР°РµС‚ tar.gz СЃ РјРёРЅРёРјР°Р»СЊРЅС‹Рј rootfs (busybox + symlink /bin/sh).
Future<void> writeRootfsArchive(String path) async {
  final archive = Archive();
  final dir = ArchiveFile('bin/', 0, null)
    ..isFile = false
    ..mode = 0x1ED; // 755
  archive.addFile(dir);

  final busybox = ArchiveFile(
    'bin/busybox',
    4096,
    List<int>.filled(4096, 0x41),
  )..mode = 0x1ED;
  archive.addFile(busybox);

  final sh = ArchiveFile('bin/sh', 0, null)
    ..isFile = true
    ..isSymbolicLink = true
    ..nameOfLinkedFile = '/bin/busybox'
    ..mode = 0x1FF; // 777
  archive.addFile(sh);

  final tarBytes = TarEncoder().encode(archive);
  final gzBytes = GZipEncoder().encode(tarBytes)!;
  await File(path).writeAsBytes(gzBytes, flush: true);
}

void main() {
  group('TerminalBridge.buildProotCommand', () {
    String command() => TerminalBridge.buildProotCommand(
          nativeDir: '/data/app/lib/arm64',
          rootfs: '/data/user/0/pkg/files/rootfs',
          shared: '/storage/emulated/0/Shared/XunCode',
        );

    test('uses new libproot.so with root and symlink flags', () {
      final cmd = command();
      final tokens = cmd.split(' ');
      expect(tokens.first, '/data/app/lib/arm64/libproot.so');
      expect(tokens, containsAllInOrder(['-0', '--link2symlink']));
    });

    test('passes rootfs and internal working directory', () {
      final tokens = command().split(' ');
      final r = tokens.indexOf('-r');
      expect(r, greaterThan(0));
      expect(tokens[r + 1], '/data/user/0/pkg/files/rootfs');
      final w = tokens.indexOf('-w');
      expect(tokens[w + 1], '/home/user');
    });

    test('binds system dirs and shared folder', () {
      final tokens = command().split(' ');
      expect(tokens, containsAllInOrder(['-b', '/dev']));
      expect(tokens, containsAllInOrder(['-b', '/proc']));
      expect(tokens, containsAllInOrder(['-b', '/sys']));
      expect(tokens, containsAllInOrder(['-b', '/dev/urandom:/dev/random']));
      expect(tokens, containsAllInOrder(['-b', '/proc/self/fd:/dev/fd']));
      expect(tokens, containsAllInOrder(['-b', '/storage/emulated/0/Shared/XunCode:/sdcard/XunCode']));
      expect(tokens, containsAllInOrder(['-b', '/storage/emulated/0/Shared/XunCode:/home/user']));
    });

    test('does not bind raw /sdcard (causes Permission denied warnings)', () {
      final tokens = command().split(' ');
      expect(tokens.contains('/sdcard'), isFalse);
    });

    test('wraps shell in /usr/bin/env with guest HOME/TMPDIR/PATH', () {
      final tokens = command().split(' ');
      final envIdx = tokens.indexOf('/usr/bin/env');
      expect(envIdx, greaterThan(0));
      expect(tokens.sublist(envIdx), [
        '/usr/bin/env',
        'HOME=/home/user',
        'TMPDIR=/tmp',
        'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
        '/bin/sh',
        '-l',
      ]);
    });
  });

  group('TerminalBridge.isRootfsHealthy', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('xuncode_rootfs_test_');
    });

    tearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    test('rejects empty path and missing rootfs', () async {
      expect(await TerminalBridge.isRootfsHealthy(''), isFalse);
      expect(
        await TerminalBridge.isRootfsHealthy('${tmp.path}/does-not-exist'),
        isFalse,
      );
    });

    test('accepts healthy rootfs with busybox and sh symlink', () async {
      final root = await createHealthyRootfs(tmp);
      expect(await TerminalBridge.isRootfsHealthy(root.path), isTrue);
    });

    test('rejects rootfs without busybox', () async {
      final root = await createHealthyRootfs(tmp);
      await File('${root.path}/bin/busybox').delete();
      expect(await TerminalBridge.isRootfsHealthy(root.path), isFalse);
    });

    test('rejects zero-byte busybox', () async {
      final root = await createHealthyRootfs(tmp);
      await File('${root.path}/bin/busybox').writeAsBytes([]);
      expect(await TerminalBridge.isRootfsHealthy(root.path), isFalse);
    });

    test('rejects rootfs where /bin/sh is a directory (FUSE corruption)', () async {
      final root = await createHealthyRootfs(tmp);
      await Link('${root.path}/bin/sh').delete();
      await Directory('${root.path}/bin/sh').create();
      expect(await TerminalBridge.isRootfsHealthy(root.path), isFalse);
    });

    test('rejects rootfs with empty /bin/sh file', () async {
      final root = await createHealthyRootfs(tmp);
      await Link('${root.path}/bin/sh').delete();
      await File('${root.path}/bin/sh').writeAsBytes([]);
      expect(await TerminalBridge.isRootfsHealthy(root.path), isFalse);
    });

    test('rejects symlink pointing to non-busybox', () async {
      final root = await createHealthyRootfs(tmp);
      await Link('${root.path}/bin/sh').delete();
      await File('${root.path}/bin/other').writeAsBytes([1, 2, 3]);
      await Link('${root.path}/bin/sh').create('/bin/other');
      expect(await TerminalBridge.isRootfsHealthy(root.path), isFalse);
    });
  });

  group('TerminalBridge.extractRootfsArchive', () {
    late Directory tmp;
    late String gzPath;
    late String tarPath;
    late String rootPath;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('xuncode_extract_test_');
      gzPath = '${tmp.path}/rootfs.tar.gz';
      tarPath = '${tmp.path}/rootfs.tar';
      rootPath = '${tmp.path}/root';
      await writeRootfsArchive(gzPath);

      // Р”Р»СЏ Dart-С„РѕР»Р±СЌРєР° РЅСѓР¶РµРЅ СЂР°СЃРїР°РєРѕРІР°РЅРЅС‹Р№ tar (РєР°Рє РІ extractEmbeddedRootfs).
      final gzBytes = await File(gzPath).readAsBytes();
      final tarBytes = GZipDecoder().decodeBytes(gzBytes);
      await File(tarPath).writeAsBytes(tarBytes, flush: true);
    });

    tearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    test('extracts archive and preserves /bin/sh symlink', () async {
      await TerminalBridge.extractRootfsArchive(gzPath, tarPath, rootPath, null);

      expect(await TerminalBridge.isRootfsHealthy(rootPath), isTrue);
      expect(await File('$rootPath/bin/busybox').length(), 4096);
      expect(
        await FileSystemEntity.isLink('$rootPath/bin/sh'),
        isTrue,
        reason: 'rootfs must preserve symlink /bin/sh -> /bin/busybox',
      );
      expect(await Link('$rootPath/bin/sh').target(), contains('busybox'));
    });

    test('re-extracts over a broken rootfs left from previous attempt', () async {
      // РРјРёС‚РёСЂСѓРµРј Р±РёС‚С‹Р№ rootfs: /bin/sh вЂ” РґРёСЂРµРєС‚РѕСЂРёСЏ, busybox РїСѓСЃС‚РѕР№.
      await Directory('$rootPath/bin/sh').create(recursive: true);
      await File('$rootPath/bin/busybox').writeAsBytes([]);

      await TerminalBridge.extractRootfsArchive(gzPath, tarPath, rootPath, null);

      expect(await TerminalBridge.isRootfsHealthy(rootPath), isTrue);
      expect(await FileSystemEntity.isLink('$rootPath/bin/sh'), isTrue);
    });

    test('reports progress during extraction', () async {
      final stages = <String>[];
      final progress = <double>[];
      await TerminalBridge.extractRootfsArchive(
        gzPath,
        tarPath,
        rootPath,
        (p, s) {
          progress.add(p);
          stages.add(s);
        },
      );

      expect(stages, isNotEmpty);
      expect(progress, isNotEmpty);
    });

    test('Dart fallback path rejects archive without busybox', () async {
      // РЎРѕР·РґР°С‘Рј tar.gz Р±РµР· busybox Рё Р±РёС‚С‹Р№ tar РґР»СЏ Dart-С„РѕР»Р±СЌРєР°.
      final archive = Archive();
      archive.addFile(ArchiveFile('bin/sh', 0, null)
        ..isFile = true
        ..isSymbolicLink = true
        ..nameOfLinkedFile = '/bin/busybox');
      final badTar = TarEncoder().encode(archive);
      final badGz = GZipEncoder().encode(badTar)!;
      final badGzPath = '${tmp.path}/bad.tar.gz';
      final badTarPath = '${tmp.path}/bad.tar';
      await File(badGzPath).writeAsBytes(badGz);
      await File(badTarPath).writeAsBytes(badTar);

      await expectLater(
        TerminalBridge.extractRootfsArchive(
          badGzPath,
          badTarPath,
          rootPath,
          null,
        ),
        throwsA(isA<StateError>()),
      );
    });
  });
}
