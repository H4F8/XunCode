import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xuncode/services/terminal_service.dart';

/// Создаёт минимальный rootfs, который проходит TerminalBridge.isRootfsHealthy.
Future<Directory> createHealthyRootfs(Directory parent) async {
  final root = Directory('${parent.path}/rootfs');
  await Directory('${root.path}/bin').create(recursive: true);
  final busybox = File('${root.path}/bin/busybox');
  await busybox.writeAsBytes(List<int>.filled(4096, 0x41));
  await Link('${root.path}/bin/sh').create('/bin/busybox');
  return root;
}

/// Собирает tar.gz с минимальным rootfs (busybox + symlink /bin/sh).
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
      await File('${root.path}/bin/busybox').writeAsBytes([1, 2, 3]);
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
      await Directory('$rootPath/bin/sh').create(recursive: true);
      await File('$rootPath/bin/busybox').writeAsBytes([]);

      await TerminalBridge.extractRootfsArchive(gzPath, tarPath, rootPath, null);

      expect(await TerminalBridge.isRootfsHealthy(rootPath), isTrue);
      expect(await FileSystemEntity.isSymbolicLink('$rootPath/bin/sh'), isTrue);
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
