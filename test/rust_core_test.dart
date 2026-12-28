import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xuncode/services/rust_core.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.xunkal1.xuncode/core');
  final recorded = <Map<String, dynamic>>[];

  void mockCore(
    Future<Map<String, dynamic>> Function(
      String method,
      Map<String, dynamic> args,
    ) handler,
  ) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'invoke') return null;
      final callArgs = Map<String, dynamic>.from(call.arguments as Map);
      final method = callArgs['method'] as String;
      final decoded =
          jsonDecode(callArgs['args'] as String) as Map<String, dynamic>;
      recorded.add({'method': method, 'args': decoded});
      return jsonEncode(await handler(method, decoded));
    });
  }

  tearDown(() {
    recorded.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('unwraps ok envelope for file operations', () async {
    mockCore((method, args) async {
      switch (method) {
        case 'fs.readFile':
          return {'ok': true, 'result': 'hello'};
        case 'fs.writeFile':
        case 'fs.createDir':
          return {'ok': true, 'result': true};
        case 'fs.listDir':
          return {
            'ok': true,
            'result': [
              {'name': 'a.txt', 'path': '/w/a.txt', 'isDir': false},
            ],
          };
        default:
          return {'ok': false, 'error': 'unexpected $method'};
      }
    });

    expect(await RustCore.readFile('/w/a.txt'), 'hello');
    await RustCore.writeFile('/w/a.txt', 'hello', append: true);
    await RustCore.createDir('/w/sub');
    final list = await RustCore.listDir('/w');
    expect(list, [
      {'name': 'a.txt', 'path': '/w/a.txt', 'isDir': false},
    ]);

    expect(recorded[0], {
      'method': 'fs.readFile',
      'args': {'path': '/w/a.txt'},
    });
    expect(recorded[1]['method'], 'fs.writeFile');
    expect(recorded[1]['args'], {
      'path': '/w/a.txt',
      'data': 'hello',
      'append': true,
    });
  });

  test('parses stat, findFiles and extractArchive results', () async {
    mockCore((method, args) async {
      switch (method) {
        case 'fs.stat':
          return {
            'ok': true,
            'result': {
              'size': 42,
              'modifiedMs': 1000,
              'createdMs': 2000,
              'isFile': true,
              'isDir': false,
            },
          };
        case 'workspace.findFiles':
          return {
            'ok': true,
            'result': ['/w/a.dart', '/w/lib/b.dart'],
          };
        case 'archive.extract':
          return {'ok': true, 'result': 3};
        default:
          return {'ok': false, 'error': 'unexpected $method'};
      }
    });

    final stat = await RustCore.stat('/w/a.dart');
    expect(stat, isNotNull);
    expect(stat!['size'], 42);
    expect(stat['isFile'], true);
    expect(stat['isDir'], false);
    expect(stat['modified'], DateTime.fromMillisecondsSinceEpoch(1000).toIso8601String());

    final files = await RustCore.findFiles('/w', '**/*.dart');
    expect(files, ['/w/a.dart', '/w/lib/b.dart']);
    expect(recorded.last['args'], {
      'root': '/w',
      'pattern': '**/*.dart',
      'limit': 1000,
    });

    expect(await RustCore.extractArchive('/tmp/a.tar.gz', '/w'), 3);
  });

  test('starts, queries and stops native proxy relay', () async {
    mockCore((method, args) async {
      switch (method) {
        case 'proxy.start':
          return {'ok': true, 'result': 45678};
        case 'proxy.status':
          return {
            'ok': true,
            'result': {'port': 45678},
          };
        case 'proxy.stop':
          return {'ok': true, 'result': true};
        default:
          return {'ok': false, 'error': 'unexpected $method'};
      }
    });

    final port = await RustCore.startProxy(
      '10.0.0.1',
      1080,
      username: 'u',
      password: 'p',
    );
    expect(port, 45678);
    expect(recorded.last['args'], {
      'host': '10.0.0.1',
      'port': 1080,
      'username': 'u',
      'password': 'p',
    });
    expect(await RustCore.proxyPort(), 45678);
    expect(await RustCore.stopProxy(), isTrue);
  });

  test('exposes native git sync methods', () async {
    mockCore((method, args) async {
      switch (method) {
        case 'git.listRepos':
          return {
            'ok': true,
            'result': [
              {
                'fullName': 'H4F8/XunCode',
                'defaultBranch': 'main',
                'isPrivate': false,
              },
            ],
          };
        case 'git.status':
        case 'git.pull':
          return {
            'ok': true,
            'result': {
              'branch': 'main',
              'headSha': 'abc',
              'treeSha': 'def',
              'remoteEmpty': false,
              'added': ['a.txt'],
              'modified': <String>[],
              'deleted': <String>[],
              'unchanged': 2,
              'skipped': 0,
            },
          };
        case 'git.push':
          return {'ok': true, 'result': '0123456789abcdef'};
        default:
          return {'ok': false, 'error': 'unexpected $method'};
      }
    });

    final proxy = {
      'type': 'socks5',
      'host': '127.0.0.1',
      'port': 1080,
      'username': 'u',
      'password': 'p',
    };
    final repos = await RustCore.gitListRepos('tok', proxy: proxy);
    expect(repos.single['fullName'], 'H4F8/XunCode');
    expect(recorded.last['method'], 'git.listRepos');
    expect(recorded.last['args'], {'token': 'tok', 'proxy': proxy});

    final status = await RustCore.gitCheckStatus(
      token: 'tok',
      owner: 'H4F8',
      repo: 'XunCode',
      branch: 'main',
      localPath: '/w',
      proxy: proxy,
    );
    expect(status['added'], ['a.txt']);
    expect(recorded.last['method'], 'git.status');

    final pulled = await RustCore.gitPull(
      token: 'tok',
      owner: 'H4F8',
      repo: 'XunCode',
      localPath: '/w',
    );
    expect(pulled['unchanged'], 2);
    expect(recorded.last['args']['branch'], isNull);

    final sha = await RustCore.gitPush(
      token: 'tok',
      owner: 'H4F8',
      repo: 'XunCode',
      localPath: '/w',
      message: 'sync',
    );
    expect(sha, '0123456789abcdef');
    expect(recorded.last['args']['message'], 'sync');
  });

  test('throws RustCoreException when native returns error envelope', () async {
    mockCore((method, args) async {
      return {'ok': false, 'error': 'path is a directory: $method'};
    });

    await expectLater(
      RustCore.readFile('/w'),
      throwsA(
        isA<RustCoreException>().having(
          (e) => e.message,
          'message',
          contains('path is a directory'),
        ),
      ),
    );
  });
}
