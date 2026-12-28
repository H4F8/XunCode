import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Тип прокси из настроек.
enum ProxyType { direct, http, https, socks5 }

ProxyType parseProxyType(String? raw) {
  switch ((raw ?? '').toLowerCase()) {
    case 'http':
      return ProxyType.http;
    case 'https':
      return ProxyType.https;
    case 'socks5':
    case 'socks':
      return ProxyType.socks5;
    default:
      return ProxyType.direct;
  }
}

String proxyTypeWire(ProxyType t) {
  switch (t) {
    case ProxyType.direct:
      return 'direct';
    case ProxyType.http:
      return 'http';
    case ProxyType.https:
      return 'https';
    case ProxyType.socks5:
      return 'socks5';
  }
}

/// Настройки прокси. Хранятся в SharedPreferences под ключами
/// `proxy.enabled`, `proxy.type`, `proxy.host`, `proxy.port`,
/// `proxy.username`, `proxy.password`.
class ProxySettings {
  final bool enabled;
  final ProxyType type;
  final String host;
  final int port;
  final String username;
  final String password;

  const ProxySettings({
    this.enabled = false,
    this.type = ProxyType.http,
    this.host = '',
    this.port = 8080,
    this.username = '',
    this.password = '',
  });

  bool get usable =>
      enabled && type != ProxyType.direct && host.trim().isNotEmpty && port > 0;

  bool get isSocks => type == ProxyType.socks5;

  static ProxySettings _cached = const ProxySettings();
  static bool _loaded = false;
  static bool _overrideForTests = false;

  static ProxySettings get current => _cached;

  static Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    _cached = ProxySettings(
      enabled: prefs.getBool('proxy.enabled') ?? false,
      type: parseProxyType(prefs.getString('proxy.type')),
      host: prefs.getString('proxy.host') ?? '',
      port: prefs.getInt('proxy.port') ?? 8080,
      username: prefs.getString('proxy.username') ?? '',
      password: prefs.getString('proxy.password') ?? '',
    );
    _loaded = true;
  }

  static Future<void> ensureLoaded() async {
    if (_loaded || _overrideForTests) return;
    try {
      await init();
    } catch (_) {
      _loaded = true;
    }
  }

  static Future<void> save(ProxySettings next) async {
    _cached = next;
    _loaded = true;
    _overrideForTests = false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('proxy.enabled', next.enabled);
    await prefs.setString('proxy.type', proxyTypeWire(next.type));
    await prefs.setString('proxy.host', next.host.trim());
    await prefs.setInt('proxy.port', next.port);
    await prefs.setString('proxy.username', next.username);
    await prefs.setString('proxy.password', next.password);
    await _SocksRelay.invalidate();
  }

  /// Только для unit-тестов.
  static void overrideForTests(ProxySettings s) {
    _cached = s;
    _loaded = true;
    _overrideForTests = true;
    _SocksRelay.invalidate();
  }

  ProxySettings copyWith({
    bool? enabled,
    ProxyType? type,
    String? host,
    int? port,
    String? username,
    String? password,
  }) =>
      ProxySettings(
        enabled: enabled ?? this.enabled,
        type: type ?? this.type,
        host: host ?? this.host,
        port: port ?? this.port,
        username: username ?? this.username,
        password: password ?? this.password,
      );
}

/// HTTP-клиент приложения с поддержкой HTTP/HTTPS и SOCKS5 прокси.
///
/// Dart `HttpClient` штатно умеет только HTTP-прокси (`PROXY host:port`,
/// CONNECT-туннель) и прокси-аутентификацию. Для SOCKS5 поднимается
/// локальный HTTP-прокси-релей на loopback: он принимает CONNECT (и
/// absolute-form HTTP-запросы) от `HttpClient`, открывает SOCKS5-туннель
/// (RFC 1928, при наличии логина/пароля — RFC 1929) и перекачивает байты.
/// Доменное имя передаётся прокси как ATYP=domain, чтобы DNS резолвился на
/// стороне прокси (аналог socks5h).
class AppHttp {
  AppHttp._();

  static ProxySettings _cfg() => ProxySettings.current;

  /// Настраивает `HttpClient` под текущие настройки прокси.
  static void configureHttpClient(HttpClient client) {
    final cfg = _cfg();
    if (!cfg.usable) return;

    String upstreamHost = cfg.host;
    int upstreamPort = cfg.port;

    if (cfg.isSocks) {
      // Для SOCKS5 используется локальный HTTP-релей.
      final relay = _SocksRelay.instance;
      if (relay.port <= 0) {
        // Релей ещё не запущен — попробуем запустить синхронно нельзя,
        // поэтому HttpClient попросит прокси при первом запросе через
        // ensureStarted() в AppHttp.dio/client(). Здесь оставляем DIRECT
        // до старта.
        return;
      }
      upstreamHost = '127.0.0.1';
      upstreamPort = relay.port;
    }

    final host = upstreamHost;
    final port = upstreamPort;
    client.findProxy = (uri) {
      if (uri.host == '127.0.0.1' || uri.host == 'localhost') return 'DIRECT';
      return 'PROXY $host:$port';
    };
    if (cfg.username.isNotEmpty) {
      client.authenticateProxy = (proxyHost, proxyPort, scheme, realm) async {
        client.addProxyCredentials(
          proxyHost,
          proxyPort,
          realm ?? '',
          HttpClientBasicCredentials(cfg.username, cfg.password),
        );
        return true;
      };
    }
  }

  /// Новый `HttpClient` с применёнными настройками прокси.
  static HttpClient newHttpClient() {
    final client = HttpClient();
    configureHttpClient(client);
    return client;
  }

  /// Dio с прокси и собственным IO-адаптером.
  static Dio dio({BaseOptions? options}) {
    final d = Dio(options);
    d.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: newHttpClient,
    );
    return d;
  }

  /// `http.Client` с прокси (для `package:http` вызовов).
  static http.Client client() => IOClient(newHttpClient());

  /// Запускает локальный SOCKS5-релей, если он нужен текущим настройкам.
  /// Вызывать один раз при старте приложения и после смены настроек.
  static Future<void> prepare() async {
    await ProxySettings.ensureLoaded();
    final cfg = _cfg();
    if (cfg.usable && cfg.isSocks) {
      await _SocksRelay.ensureStarted(cfg);
    }
  }
}

/// Локальный HTTP-прокси, туннелирующий соединения в SOCKS5.
class _SocksRelay {
  _SocksRelay._(this.cfg);

  final ProxySettings cfg;
  ServerSocket? _server;
  static _SocksRelay? _current;
  static String? _key;

  int get port => _server?.port ?? 0;

  static _SocksRelay instance = _SocksRelay._(const ProxySettings());

  static Future<void> invalidate() async {
    final old = _current;
    _current = null;
    _key = null;
    instance = _SocksRelay._(const ProxySettings());
    await old?.close();
  }

  static Future<void> ensureStarted(ProxySettings cfg) async {
    final key = '${cfg.host}:${cfg.port}:${cfg.username}:${cfg.password}';
    if (_current != null && _key == key && (_current!._server != null)) {
      instance = _current!;
      return;
    }
    await invalidate();
    final relay = _SocksRelay._(cfg);
    await relay._start();
    _current = relay;
    _key = key;
    instance = relay;
  }

  Future<void> _start() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen((client) {
      _RelayConnection(cfg, client).run();
    }, onError: (_) {});
  }

  Future<void> close() async {
    final s = _server;
    _server = null;
    try {
      await s?.close();
    } catch (_) {}
  }
}

/// Одно клиентское соединение локального HTTP-прокси.
class _RelayConnection {
  _RelayConnection(this.cfg, this.client);

  final ProxySettings cfg;
  final Socket client;
  final _headerBuf = BytesBuilder(copy: false);
  _RawTunnel? _upstream;
  StreamSubscription<Uint8List>? _clientSub;
  bool _handled = false;
  bool _closed = false;
  bool _paused = false;
  bool _pendingFlush = false;

  void run() {
    _clientSub = client.listen(
      _onClientData,
      onError: (_) => _close(),
      onDone: _close,
      cancelOnError: true,
    );
  }

  /// Приостанавливает/возобновляет чтение от клиента вместе с чтением из
  /// туннеля, чтобы не переполнять буферы сокетов при больших передачах.
  void _setPaused(bool pause) {
    if (_paused == pause || _closed) return;
    _paused = pause;
    if (pause) {
      _clientSub?.pause();
      _upstream?.pauseReading();
    } else {
      _clientSub?.resume();
      _upstream?.resumeReading();
    }
  }

  void _onClientData(Uint8List data) {
    if (_closed) return;
    if (_handled) {
      final up = _upstream;
      if (up == null) return;
      if (!up.send(data)) {
        // Буфер туннеля полон — притормаживаем клиента до сброса.
        _setPaused(true);
      }
      return;
    }
    _headerBuf.add(data);
    final bytes = _headerBuf.toBytes();
    final sep = _indexOfHeaderEnd(bytes);
    if (sep < 0) {
      if (bytes.length > 128 * 1024) _close();
      return;
    }
    _handled = true;
    final headerText = latin1.decode(bytes.sublist(0, sep));
    final rest = bytes.sublist(sep + 4);
    _headerBuf.clear();
    _handleRequest(headerText, rest);
  }

  static int _indexOfHeaderEnd(List<int> bytes) {
    for (var i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }

  Future<void> _handleRequest(String headerText, List<int> rest) async {
    final lines = headerText.split('\r\n');
    if (lines.isEmpty) {
      _close();
      return;
    }
    final reqLine = lines.first;
    final parts = reqLine.split(' ');
    if (parts.length < 3) {
      _close();
      return;
    }
    final method = parts[0];
    String target = parts[1];
    final proto = parts[2];
    final headers = lines.skip(1).where((l) => l.isNotEmpty).toList();

    String host;
    int port;
    bool isConnect;
    if (method.toUpperCase() == 'CONNECT') {
      isConnect = true;
      final hp = _splitHostPort(target, 443);
      if (hp == null) {
        _close();
        return;
      }
      host = hp.$1;
      port = hp.$2;
    } else {
      isConnect = false;
      final uri = Uri.tryParse(target);
      if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
        _close();
        return;
      }
      host = uri.host;
      port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
      target = uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;
      if (target.isEmpty) target = '/';
    }

    final tunnel = _RawTunnel(cfg, host, port);
    _upstream = tunnel;
    try {
      await tunnel.connect();
    } catch (_) {
      _writeClient(latin1.encode('HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n'));
      _close();
      return;
    }
    if (_closed) {
      tunnel.close();
      return;
    }

    tunnel.onData = (chunk) async {
      if (_closed) return;
      _pendingFlush = true;
      client.add(chunk);
      try {
        await client.flush();
      } catch (_) {
        _close();
        return;
      }
      _pendingFlush = false;
      if (_paused) _setPaused(false);
    };
    tunnel.onClosed = _closeFromUpstream;

    if (isConnect) {
      _writeClient(latin1.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));
    } else {
      final filtered = <String>[];
      for (final h in headers) {
        final lower = h.toLowerCase();
        if (lower.startsWith('proxy-connection:') ||
            lower.startsWith('proxy-authorization:')) {
          continue;
        }
        filtered.add(h);
      }
      filtered.add('Connection: close');
      final rebuilt = '$method $target $proto\r\n${filtered.join('\r\n')}\r\n\r\n';
      tunnel.send(Uint8List.fromList(latin1.encode(rebuilt)));
    }
    if (rest.isNotEmpty) {
      tunnel.send(Uint8List.fromList(rest));
    }
    tunnel.startReading();
  }

  static (String, int)? _splitHostPort(String s, int defaultPort) {
    if (s.startsWith('[')) {
      final end = s.indexOf(']');
      if (end < 0) return null;
      final host = s.substring(1, end);
      final rest = s.substring(end + 1);
      if (rest.startsWith(':')) {
        final p = int.tryParse(rest.substring(1));
        return p == null ? null : (host, p);
      }
      return (host, defaultPort);
    }
    final idx = s.lastIndexOf(':');
    if (idx < 0) return (s, defaultPort);
    final host = s.substring(0, idx);
    final p = int.tryParse(s.substring(idx + 1));
    if (host.isEmpty || p == null || p <= 0 || p > 65535) return null;
    return (host, p);
  }

  void _writeClient(List<int> bytes) {
    try {
      client.add(bytes);
    } catch (_) {}
  }

  /// Апстрим закрыл соединение (обычная ситуация для `Connection: close`):
  /// сначала дожидаемся отправки уже принятых байт клиенту, и только потом
  /// закрываем его сокет. Иначе ответ обрывается на полуслове.
  Future<void> _closeFromUpstream() async {
    if (_closed) return;
    _closed = true;
    _clientSub?.cancel();
    // Если предыдущий flush ещё в процессе — дожидаемся его, иначе
    // client.destroy() оборвал бы ответ до отправки байт клиенту.
    if (_pendingFlush) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    try {
      await client.flush();
    } catch (_) {}
    try {
      await client.close();
    } catch (_) {}
    try {
      client.destroy();
    } catch (_) {}
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    _clientSub?.cancel();
    _upstream?.close();
    try {
      client.destroy();
    } catch (_) {}
  }
}

enum _TunnelState { greeting, auth, connect, tunnel, closed }

/// Соединение с SOCKS5-прокси поверх RawSocket с рукопожатием и
/// двусторонней перекачкой байт с backpressure.
class _RawTunnel {
  _RawTunnel(this.cfg, this.destHost, this.destPort);

  final ProxySettings cfg;
  final String destHost;
  final int destPort;

  RawSocket? _raw;
  StreamSubscription<RawSocketEvent>? _sub;

  _TunnelState _state = _TunnelState.greeting;
  final _in = <int>[];
  // Пакеты рукопожатия SOCKS5 отправляются сразу.
  final _out = <int>[];
  int _outOffset = 0;
  // Данные приложения копятся до перехода в состояние tunnel: иначе
  // HTTP-запрос ушёл бы в сокет раньше SOCKS5-рукопожатия.
  final _pending = <int>[];
  int _pendingOffset = 0;
  bool _writeEventsOn = false;

  Future<void> Function(Uint8List chunk)? onData;
  void Function()? onClosed;

  Future<void> connect() async {
    final task = await RawSocket.startConnect(cfg.host, cfg.port)
        .timeout(const Duration(seconds: 15));
    final raw = await task.socket.timeout(const Duration(seconds: 15));
    _raw = raw;
    raw.setOption(SocketOption.tcpNoDelay, true);
    raw.writeEventsEnabled = false;
    raw.readEventsEnabled = false;
    _sub = raw.listen(
      _onEvent,
      onError: (_) => _fail(),
      onDone: _fail,
      cancelOnError: true,
    );
    _sendRaw(buildSocks5Greeting(cfg.username, cfg.password));
    _enableRead();
  }

  void startReading() {
    if (_state == _TunnelState.tunnel) _enableRead();
  }

  /// Ставит данные в очередь на отправку. Возвращает false, если очередь
  /// стала слишком большой и отправителю стоит притормозить чтение.
  bool send(Uint8List data) {
    if (_state == _TunnelState.closed) return true;
    _pending.addAll(data);
    if (_state == _TunnelState.tunnel) _flushPending();
    return _pending.length - _pendingOffset < 512 * 1024;
  }

  void _enableRead() {
    final raw = _raw;
    if (raw == null) return;
    if (!raw.readEventsEnabled) raw.readEventsEnabled = true;
  }

  void _disableRead() {
    final raw = _raw;
    if (raw == null) return;
    if (raw.readEventsEnabled) raw.readEventsEnabled = false;
  }

  void _sendRaw(List<int> bytes) {
    _out.addAll(bytes);
    _flushOut();
  }

  int _writeQueue(RawSocket raw, List<int> queue, int offset) {
    var off = offset;
    while (off < queue.length) {
      final n = raw.write(queue.sublist(off));
      if (n <= 0) break;
      off += n;
    }
    if (off >= queue.length) {
      queue.clear();
      return 0;
    }
    return off;
  }

  void _flushPending() {
    final raw = _raw;
    if (raw == null) return;
    _pendingOffset = _writeQueue(raw, _pending, _pendingOffset);
    // Сжимаем уже отправленный префикс, чтобы очередь не росла бесконечно.
    if (_pendingOffset > 0) {
      if (_pendingOffset >= _pending.length) {
        _pending.clear();
        _pendingOffset = 0;
      } else if (_pendingOffset > 256 * 1024) {
        _pending.removeRange(0, _pendingOffset);
        _pendingOffset = 0;
      }
    }
    _updateWriteEvents();
  }

  void _flushOut() {
    final raw = _raw;
    if (raw == null) return;
    _outOffset = _writeQueue(raw, _out, _outOffset);
    if (_state == _TunnelState.tunnel && _pending.isNotEmpty) {
      _pendingOffset = _writeQueue(raw, _pending, _pendingOffset);
    }
    _updateWriteEvents();
  }

  void _updateWriteEvents() {
    final raw = _raw;
    if (raw == null) return;
    final need = _outOffset < _out.length ||
        (_state == _TunnelState.tunnel && _pendingOffset < _pending.length);
    if (need != _writeEventsOn) {
      _writeEventsOn = need;
      raw.writeEventsEnabled = need;
    }
  }

  void pauseReading() {
    final raw = _raw;
    if (raw != null) raw.readEventsEnabled = false;
  }

  void resumeReading() {
    final raw = _raw;
    if (raw != null && _state != _TunnelState.closed) {
      raw.readEventsEnabled = true;
    }
  }

  void _onEvent(RawSocketEvent event) {
    if (_state == _TunnelState.closed) return;
    switch (event) {
      case RawSocketEvent.write:
        _flushOut();
        break;
      case RawSocketEvent.read:
        _drainRead();
        break;
      case RawSocketEvent.readClosed:
      case RawSocketEvent.closed:
        _fail();
        break;
    }
  }

  void _drainRead() {
    final raw = _raw;
    if (raw == null) return;
    while (true) {
      final chunk = raw.read();
      if (chunk == null || chunk.isEmpty) break;
      if (_state == _TunnelState.tunnel) {
        if (onData != null) {
          // Backpressure: приостанавливаем чтение из прокси, пока данные
          // не уйдут в клиентский сокет.
          _disableRead();
          final cb = onData!;
          cb(chunk).whenComplete(() {
            if (_state == _TunnelState.tunnel) _enableRead();
          });
          return;
        }
      } else {
        _in.addAll(chunk);
        _advanceHandshake();
        if (_state == _TunnelState.closed) return;
        if (_state == _TunnelState.tunnel) {
          // Остаток после рукопожатия — это уже данные приложения.
          if (_in.isNotEmpty) {
            final data = Uint8List.fromList(_in);
            _in.clear();
            if (onData != null) {
              _disableRead();
              final cb = onData!;
              cb(data).whenComplete(() {
                if (_state == _TunnelState.tunnel) _enableRead();
              });
              return;
            }
          }
          break;
        }
      }
    }
  }

  void _advanceHandshake() {
    switch (_state) {
      case _TunnelState.greeting:
        if (_in.length < 2) return;
        final ver = _in[0];
        final method = _in[1];
        if (ver != 0x05 || method == 0xFF) {
          _fail();
          return;
        }
        _in.removeRange(0, 2);
        if (method == 0x02) {
          _state = _TunnelState.auth;
          _sendRaw(buildSocks5Auth(cfg.username, cfg.password));
          _advanceHandshake();
        } else if (method == 0x00) {
          _state = _TunnelState.connect;
          _sendConnect();
        } else {
          _fail();
        }
        break;
      case _TunnelState.auth:
        if (_in.length < 2) return;
        final ok = _in[1] == 0x00;
        _in.removeRange(0, 2);
        if (!ok) {
          _fail();
          return;
        }
        _state = _TunnelState.connect;
        _sendConnect();
        break;
      case _TunnelState.connect:
        if (_in.length < 4) return;
        if (_in[0] != 0x05) {
          _fail();
          return;
        }
        final rep = _in[1];
        final atyp = _in[3];
        int addrLen;
        if (atyp == 0x01) {
          addrLen = 4;
        } else if (atyp == 0x04) {
          addrLen = 16;
        } else if (atyp == 0x03) {
          if (_in.length < 5) return;
          addrLen = _in[4] + 1;
        } else {
          _fail();
          return;
        }
        final total = 4 + addrLen + 2;
        if (_in.length < total) return;
        _in.removeRange(0, total);
        if (rep != 0x00) {
          _fail();
          return;
        }
        _state = _TunnelState.tunnel;
        _flushPending();
        break;
      case _TunnelState.tunnel:
      case _TunnelState.closed:
        break;
    }
  }

  void _sendConnect() {
    _sendRaw(buildSocks5Connect(destHost, destPort));
  }

  void _fail() {
    close();
  }

  void close() {
    if (_state == _TunnelState.closed) return;
    _state = _TunnelState.closed;
    _sub?.cancel();
    _sub = null;
    try {
      _raw?.close();
    } catch (_) {}
    _raw = null;
    final cb = onClosed;
    onClosed = null;
    cb?.call();
  }
}

/// Собирает SOCKS5-приветствие.
List<int> buildSocks5Greeting(String username, String password) {
  return [0x05, 0x01, username.isNotEmpty ? 0x02 : 0x00];
}

/// Собирает SOCKS5 CONNECT-запрос с доменным адресом (ATYP=0x03).
List<int> buildSocks5Connect(String host, int port) {
  final hostBytes = utf8.encode(host);
  return <int>[
    0x05, 0x01, 0x00, 0x03, hostBytes.length, ...hostBytes,
    (port >> 8) & 0xFF, port & 0xFF,
  ];
}

/// RFC 1929 username/password subnegotiation.
List<int> buildSocks5Auth(String username, String password) {
  final u = utf8.encode(username);
  final p = utf8.encode(password);
  return <int>[0x01, u.length, ...u, p.length, ...p];
}
