import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app/theme.dart';
import '../services/file_service.dart';
import '../services/language_service.dart';
import '../services/update_service.dart';

/// Диалог «Скачивание обновления…»: скачивает APK во временную папку,
/// показывает прогресс, запускает системный установщик.
///
/// Если разрешение «Установка неизвестных приложений» не выдано — открывает
/// системный экран настроек и предлагает повторить. При любой неудаче
/// предлагает скачать APK вручную через браузер.
class UpdateProgressDialog extends StatefulWidget {
  final GithubRelease release;
  final String? downloadUrl;

  const UpdateProgressDialog({
    super.key,
    required this.release,
    this.downloadUrl,
  });

  static Future<void> show(
    BuildContext context, {
    required GithubRelease release,
    String? downloadUrl,
  }) {
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => UpdateProgressDialog(
        release: release,
        downloadUrl: downloadUrl,
      ),
    );
  }

  @override
  State<UpdateProgressDialog> createState() => _UpdateProgressDialogState();
}

class _UpdateProgressDialogState extends State<UpdateProgressDialog> {
  CancelToken? _cancel;
  double _progress = 0;
  int _received = 0;
  int _total = 0;
  bool _downloading = true;
  bool _needsPermission = false;
  String? _error;
  String? _apkPath;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  @override
  void dispose() {
    _cancel?.cancel('dialog closed');
    super.dispose();
  }

  Future<void> _start() async {
    setState(() {
      _downloading = true;
      _progress = 0;
      _received = 0;
      _total = 0;
      _error = null;
      _needsPermission = false;
    });
    try {
      final url = widget.downloadUrl ??
          widget.release.apkAsset?.downloadUrl ??
          widget.release.downloadUrlFor(InstallPlatform.github);
      if (url.isEmpty || !url.toLowerCase().contains('.apk')) {
        throw Exception('no apk asset');
      }
      await FileService.ensureLayout();
      final fileName = UpdateService.apkFileName(widget.release.tagName);
      final destPath = '${FileService.downloadsDir}/$fileName';
      final cancel = CancelToken();
      _cancel = cancel;
      final path = await UpdateService.downloadApk(
        url: url,
        destPath: destPath,
        cancelToken: cancel,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            _received = received;
            _total = total;
            _progress = total > 0 ? received / total : 0;
          });
        },
      );
      _apkPath = path;
      if (!mounted) return;
      await _install();
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        if (mounted) Navigator.of(context).maybePop();
        return;
      }
      if (mounted) {
        setState(() {
          _downloading = false;
          _error = e.message ?? e.toString();
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _downloading = false;
          _error = '$e';
        });
      }
    }
  }

  Future<void> _install() async {
    final path = _apkPath;
    if (path == null || !mounted) return;
    final canInstall = await UpdateService.canInstallPackages();
    if (!canInstall) {
      await UpdateService.requestInstallPermission();
      if (mounted) {
        setState(() {
          _downloading = false;
          _needsPermission = true;
        });
      }
      return;
    }
    final res = await UpdateService.installApk(path);
    if (!mounted) return;
    if (res == 'ok') {
      setState(() => _downloading = false);
      return;
    }
    if (res == 'permission') {
      setState(() {
        _downloading = false;
        _needsPermission = true;
      });
      return;
    }
    setState(() {
      _downloading = false;
      _error = res;
    });
  }

  Future<void> _openBrowser() async {
    final url = widget.downloadUrl ??
        widget.release.apkAsset?.downloadUrl ??
        widget.release.downloadUrlFor(InstallPlatform.github);
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    final lang = LanguageService.of(context);
    final mb = _total > 0
        ? '${(_received / 1048576).toStringAsFixed(1)} / ${(_total / 1048576).toStringAsFixed(1)} MB'
        : '${(_received / 1048576).toStringAsFixed(1)} MB';
    return AlertDialog(
      backgroundColor: VscodeTheme.bgSidebar,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      title: Row(
        children: [
          Icon(
            _error != null
                ? Icons.error_outline
                : (_needsPermission ? Icons.security : Icons.downloading),
            size: 20,
            color: _error != null
                ? VscodeTheme.red
                : (_needsPermission ? VscodeTheme.accent : VscodeTheme.accent),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _error != null
                  ? lang.tr('update.download_failed')
                  : (_needsPermission
                      ? lang.tr('update.permission_title')
                      : lang.tr('update.downloading')),
              style: const TextStyle(color: VscodeTheme.fg, fontSize: 16),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_error == null && !_needsPermission) ...[
              LinearProgressIndicator(
                value: _total > 0 ? _progress.clamp(0.0, 1.0).toDouble() : null,
                color: VscodeTheme.accent,
                backgroundColor: VscodeTheme.bgInput,
                minHeight: 4,
              ),
              const SizedBox(height: 8),
              Text(
                mb,
                style: const TextStyle(color: VscodeTheme.fgMuted, fontSize: 11),
              ),
              const SizedBox(height: 6),
              Text(
                widget.release.tagName,
                style: const TextStyle(color: VscodeTheme.fgLabel, fontSize: 11),
              ),
            ] else if (_needsPermission) ...[
              Text(
                lang.tr('update.permission_hint'),
                style: const TextStyle(color: VscodeTheme.fgMuted, fontSize: 12.5),
              ),
            ] else ...[
              Text(
                '${_error ?? ''}',
                style: const TextStyle(color: VscodeTheme.fgMuted, fontSize: 12),
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (_downloading)
          TextButton(
            onPressed: () {
              _cancel?.cancel('user cancelled');
              Navigator.of(context).maybePop();
            },
            child: Text(lang.tr('common.cancel'),
                style: const TextStyle(color: VscodeTheme.fgMuted)),
          )
        else if (_needsPermission) ...[
          TextButton(
            onPressed: () => Navigator.of(context).maybePop(),
            child: Text(lang.tr('update.later'),
                style: const TextStyle(color: VscodeTheme.fgMuted)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: VscodeTheme.accent,
              foregroundColor: Colors.white,
            ),
            onPressed: () async {
              await UpdateService.requestInstallPermission();
              if (mounted) await _install();
            },
            child: Text(lang.tr('update.open_settings')),
          ),
        ] else if (_error != null) ...[
          TextButton(
            onPressed: () => Navigator.of(context).maybePop(),
            child: Text(lang.tr('common.close'),
                style: const TextStyle(color: VscodeTheme.fgMuted)),
          ),
          TextButton(
            onPressed: _openBrowser,
            child: Text(lang.tr('update.open_browser'),
                style: const TextStyle(color: VscodeTheme.accent)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: VscodeTheme.accent,
              foregroundColor: Colors.white,
            ),
            onPressed: _start,
            child: Text(lang.tr('common.retry')),
          ),
        ] else
          TextButton(
            onPressed: () => Navigator.of(context).maybePop(),
            child: Text(lang.tr('common.close'),
                style: const TextStyle(color: VscodeTheme.fgMuted)),
          ),
      ],
    );
  }
}
