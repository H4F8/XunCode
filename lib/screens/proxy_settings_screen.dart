import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/theme.dart';
import '../services/http_client.dart';
import '../services/language_service.dart';

/// Экран настройки прокси (HTTP / HTTPS / SOCKS5).
class ProxySettingsScreen extends StatefulWidget {
  const ProxySettingsScreen({super.key});

  @override
  State<ProxySettingsScreen> createState() => _ProxySettingsScreenState();
}

class _ProxySettingsScreenState extends State<ProxySettingsScreen> {
  bool _enabled = false;
  ProxyType _type = ProxyType.http;
  final _host = TextEditingController();
  final _port = TextEditingController(text: '8080');
  final _user = TextEditingController();
  final _pass = TextEditingController();
  bool _obscure = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final cur = ProxySettings.current;
    _enabled = cur.enabled;
    _type = cur.type;
    _host.text = cur.host;
    _port.text = cur.port > 0 ? '${cur.port}' : '8080';
    _user.text = cur.username;
    _pass.text = cur.password;
  }

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _user.dispose();
    _pass.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final lang = LanguageService.of(context, listen: false);
    final host = _host.text.trim();
    final port = int.tryParse(_port.text.trim()) ?? 0;
    if (_enabled && _type != ProxyType.direct) {
      if (host.isEmpty) {
        _snack(lang.tr('proxy.invalid_host'), error: true);
        return;
      }
      if (port <= 0 || port > 65535) {
        _snack(lang.tr('proxy.invalid_port'), error: true);
        return;
      }
    }
    setState(() => _saving = true);
    try {
      await ProxySettings.save(ProxySettings(
        enabled: _enabled,
        type: _type,
        host: host,
        port: port > 0 ? port : 8080,
        username: _user.text.trim(),
        password: _pass.text,
      ));
      try {
        await AppHttp.prepare();
      } catch (_) {}
      if (!mounted) return;
      _snack(lang.tr('proxy.saved'));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _test() async {
    final lang = LanguageService.of(context, listen: false);
    setState(() => _saving = true);
    try {
      final client = HttpClient();
      AppHttp.configureHttpClient(client);
      client.connectionTimeout = const Duration(seconds: 8);
      try {
        final req = await client
            .getUrl(Uri.parse('https://api.github.com/zen'))
            .timeout(const Duration(seconds: 12));
        final res = await req.close().timeout(const Duration(seconds: 12));
        await res.drain();
        if (!mounted) return;
        _snack(res.statusCode == 200
            ? lang.tr('proxy.test_ok')
            : '${lang.tr('proxy.test_failed')}: HTTP ${res.statusCode}',
            error: res.statusCode != 200);
      } finally {
        client.close(force: true);
      }
    } catch (e) {
      if (!mounted) return;
      _snack('${lang.tr('proxy.test_failed')}: $e', error: true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _snack(String text, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(text),
      backgroundColor: error ? VscodeTheme.red : VscodeTheme.accent,
    ));
  }

  Widget _field(
    String label,
    TextEditingController ctrl, {
    String? hint,
    bool obscure = false,
    TextInputType? keyboard,
    List<TextInputFormatter>? formatters,
  }) {
    return ListTile(
      tileColor: VscodeTheme.bgSidebar,
      dense: true,
      title: Text(label,
          style: const TextStyle(color: VscodeTheme.fg, fontSize: 13)),
      subtitle: TextField(
        controller: ctrl,
        obscureText: obscure,
        keyboardType: keyboard,
        inputFormatters: formatters,
        style: const TextStyle(color: VscodeTheme.fg, fontSize: 13),
        decoration: InputDecoration(
          hintText: hint,
          isDense: true,
          hintStyle:
              const TextStyle(color: VscodeTheme.fgMuted, fontSize: 12),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final lang = LanguageService.of(context);
    final disabled = _saving;
    return Scaffold(
      backgroundColor: VscodeTheme.bg,
      appBar: AppBar(
        title: Text(lang.tr('proxy.title')),
        backgroundColor: VscodeTheme.bgSidebar,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: VscodeTheme.fgMuted),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: ListView(
        children: [
          SwitchListTile(
            title: Text(lang.tr('proxy.enabled'),
                style: const TextStyle(color: VscodeTheme.fg, fontSize: 13)),
            value: _enabled,
            onChanged: disabled ? null : (v) => setState(() => _enabled = v),
            activeColor: VscodeTheme.accent,
            tileColor: VscodeTheme.bgSidebar,
            dense: true,
          ),
          ListTile(
            tileColor: VscodeTheme.bgSidebar,
            dense: true,
            title: Text(lang.tr('proxy.type'),
                style: const TextStyle(color: VscodeTheme.fg, fontSize: 13)),
            trailing: DropdownButton<ProxyType>(
              value: _type,
              dropdownColor: VscodeTheme.bgInput,
              style: const TextStyle(color: VscodeTheme.fg, fontSize: 13),
              underline: const SizedBox(),
              items: const [
                DropdownMenuItem(value: ProxyType.http, child: Text('HTTP')),
                DropdownMenuItem(value: ProxyType.https, child: Text('HTTPS')),
                DropdownMenuItem(
                    value: ProxyType.socks5, child: Text('SOCKS5')),
                DropdownMenuItem(
                    value: ProxyType.direct, child: Text('DIRECT')),
              ],
              onChanged: disabled
                  ? null
                  : (v) {
                      if (v == null) return;
                      setState(() {
                        _type = v;
                        if (v == ProxyType.http && _port.text == '1080') {
                          _port.text = '8080';
                        }
                        if (v == ProxyType.socks5 &&
                            (_port.text.isEmpty || _port.text == '8080')) {
                          _port.text = '1080';
                        }
                      });
                    },
            ),
          ),
          _field(lang.tr('proxy.host'), _host, hint: '127.0.0.1'),
          _field(
            lang.tr('proxy.port'),
            _port,
            hint: '8080',
            keyboard: TextInputType.number,
            formatters: [FilteringTextInputFormatter.digitsOnly],
          ),
          _field(lang.tr('proxy.username'), _user),
          ListTile(
            tileColor: VscodeTheme.bgSidebar,
            dense: true,
            title: Text(lang.tr('proxy.password'),
                style: const TextStyle(color: VscodeTheme.fg, fontSize: 13)),
            trailing: IconButton(
              icon: Icon(_obscure ? Icons.visibility_off : Icons.visibility,
                  size: 16, color: VscodeTheme.fgMuted),
              onPressed: () => setState(() => _obscure = !_obscure),
            ),
            subtitle: TextField(
              controller: _pass,
              obscureText: _obscure,
              style: const TextStyle(color: VscodeTheme.fg, fontSize: 13),
              decoration: const InputDecoration(isDense: true),
            ),
          ),
          Container(
            color: VscodeTheme.bgSidebar,
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            alignment: Alignment.centerLeft,
            child: Text(
              _type == ProxyType.socks5
                  ? lang.tr('proxy.hint_socks')
                  : lang.tr('proxy.hint_http'),
              style: const TextStyle(color: VscodeTheme.fgMuted, fontSize: 11),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: disabled ? null : _test,
                    icon: const Icon(Icons.wifi_tethering, size: 16),
                    label: Text(lang.tr('proxy.test')),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: VscodeTheme.fg,
                      side: const BorderSide(color: VscodeTheme.border),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: disabled ? null : _save,
                    icon: const Icon(Icons.save_outlined, size: 16),
                    label: Text(lang.tr('common.save')),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: VscodeTheme.accent,
                      foregroundColor: Colors.white,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
