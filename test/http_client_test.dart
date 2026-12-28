import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:xuncode/services/git_sync_service.dart';
import 'package:xuncode/services/http_client.dart';

void main() {
  group('ProxySettings', () {
    test('parseProxyType accepts http/https/socks5', () {
      expect(parseProxyType('http'), ProxyType.http);
      expect(parseProxyType('HTTPS'), ProxyType.https);
      expect(parseProxyType('socks5'), ProxyType.socks5);
      expect(parseProxyType('socks'), ProxyType.socks5);
      expect(parseProxyType('nope'), ProxyType.direct);
      expect(parseProxyType(null), ProxyType.direct);
    });

    test('usable only when enabled with host and port', () {
      expect(const ProxySettings().usable, isFalse);
      expect(
        const ProxySettings(
          enabled: true,
          type: ProxyType.http,
          host: '127.0.0.1',
          port: 8080,
        ).usable,
        isTrue,
      );
      expect(
        const ProxySettings(
          enabled: true,
          type: ProxyType.socks5,
          host: '',
          port: 1080,
        ).usable,
        isFalse,
      );
      expect(
        const ProxySettings(
          enabled: true,
          type: ProxyType.socks5,
          host: '127.0.0.1',
          port: 0,
        ).usable,
        isFalse,
      );
    });
  });

  group('SOCKS5 packets', () {
    test('greeting without auth offers method 0', () {
      expect(buildSocks5Greeting('', ''), [5, 1, 0]);
    });

    test('greeting with auth offers method 2', () {
      expect(buildSocks5Greeting('user', 'pass'), [5, 1, 2]);
    });

    test('auth packet follows RFC 1929', () {
      expect(buildSocks5Auth('u', 'pw'), [1, 1, 0x75, 2, 0x70, 0x77]);
    });

    test('connect uses domain address type and big-endian port', () {
      final req = buildSocks5Connect('example.com', 443);
      expect(req.sublist(0, 5), [5, 1, 0, 3, 11]);
      expect(utf8.decode(req.sublist(5, 16)), 'example.com');
      expect(req.sublist(16), [0x01, 0xBB]);
    });
  });

  group('HTTP proxy over local relay', () {
    test('HTTP proxy server receives absolute request through AppHttp', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      String? receivedFirstLine;
      server.listen((socket) {
        socket.listen((data) {
          if (receivedFirstLine == null) {
            receivedFirstLine = latin1.decode(data).split('\r\n').first;
            socket.add(utf8.encode(
                'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok'));
            socket.flush().then((_) => socket.close());
          }
        });
      });
      ProxySettings.overrideForTests(ProxySettings(
        enabled: true,
        type: ProxyType.http,
        host: '127.0.0.1',
        port: server.port,
      ));
      try {
        final client = AppHttp.client();
        // localhost исключён из проксирования — используем «внешний» хост.
        // HttpClient с прокси отправит запрос прокси-серверу, не резолвя хост.
        final res = await client
            .get(Uri.parse('http://example.invalid/hello'))
            .timeout(const Duration(seconds: 5));
        expect(res.statusCode, 200);
        expect(res.body, 'ok');
        expect(receivedFirstLine, 'GET http://example.invalid/hello HTTP/1.1');
        client.close();
      } finally {
        ProxySettings.overrideForTests(const ProxySettings());
        await server.close();
      }
    });

    test('SOCKS5 proxy is tunnelled through local relay for TCP', () async {
      // Фейковый SOCKS5-прокси: принимает приветствие и CONNECT, затем
      // отвечает как HTTP-сервер внутри туннеля.
      final socks = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      String? requestedHost;
      int? requestedPort;
      socks.listen((socket) {
        // Клиент (релей) может закрыть соединение раньше, чем мы успеем
        // ответить: любые ошибки сокета в тестовом сервере не должны
        // становиться необработанными исключениями зоны теста.
        socket.done.then((_) {}, onError: (_) {});
        final buf = <int>[];
        var stage = 0;
        void safeAdd(List<int> bytes) {
          try {
            socket.add(bytes);
          } catch (_) {}
        }

        socket.listen(
          (data) {
            try {
              buf.addAll(data);
              if (stage == 0 && buf.length >= 3) {
                buf.removeRange(0, 3);
                safeAdd([5, 0]);
                stage = 1;
              }
              if (stage == 1 && buf.length >= 5) {
                final len = buf[4];
                if (buf.length < 5 + len + 2) return;
                requestedHost = utf8.decode(buf.sublist(5, 5 + len));
                requestedPort = (buf[5 + len] << 8) | buf[6 + len];
                buf.removeRange(0, 5 + len + 2);
                safeAdd([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]);
                stage = 2;
              }
              if (stage == 2 && buf.isNotEmpty) {
                // Дождались HTTP-запроса внутри туннеля — отвечаем.
                buf.clear();
                safeAdd(utf8.encode(
                    'HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nsock'));
                stage = 3;
                socket.flush().then((_) => socket.close()).catchError((_) {});
              }
            } catch (_) {}
          },
          onError: (_) {},
          onDone: () {},
          cancelOnError: true,
        );
      });
      ProxySettings.overrideForTests(ProxySettings(
        enabled: true,
        type: ProxyType.socks5,
        host: '127.0.0.1',
        port: socks.port,
      ));
      try {
        await AppHttp.prepare();
        final client = AppHttp.newHttpClient();
        final req = await client
            .getUrl(Uri.parse('http://hidden.invalid/resource'))
            .timeout(const Duration(seconds: 5));
        final res = await req.close().timeout(const Duration(seconds: 5));
        final body = await res.transform(utf8.decoder).join();
        expect(res.statusCode, 200);
        expect(body, 'sock');
        expect(requestedHost, 'hidden.invalid');
        expect(requestedPort, 80);
        client.close(force: true);
      } finally {
        ProxySettings.overrideForTests(const ProxySettings());
        await AppHttp.prepare();
        await socks.close();
      }
    });
  });

  group('GitSyncService helpers', () {
    test('parseRepo accepts slug, https and ssh urls', () {
      expect(GitSyncService.parseRepo('owner/repo')!.owner, 'owner');
      expect(GitSyncService.parseRepo('owner/repo')!.repo, 'repo');
      final https = GitSyncService.parseRepo('https://github.com/H4F8/XunCode.git')!;
      expect(https.owner, 'H4F8');
      expect(https.repo, 'XunCode');
      final ssh = GitSyncService.parseRepo('git@github.com:H4F8/XunCode.git')!;
      expect(ssh.owner, 'H4F8');
      expect(ssh.repo, 'XunCode');
      expect(GitSyncService.parseRepo(''), isNull);
      expect(GitSyncService.parseRepo('justoneword'), isNull);
      expect(GitSyncService.parseRepo('bad owner/repo'), isNull);
    });

    test('blobSha matches git hash-object', () {
      // echo -n "" | git hash-object --stdin
      expect(GitSyncService.blobSha(Uint8List(0)),
          'e69de29bb2d1d6434b8b29ae775ad8c2e48c5391');
      // echo -n "hello\n" | git hash-object --stdin
      expect(GitSyncService.blobSha(utf8.encode('hello\n')),
          'ce013625030ba8dba906f756967f9e9ca394464a');
    });
  });
}
