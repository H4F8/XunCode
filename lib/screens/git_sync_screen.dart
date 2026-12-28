import 'dart:io';

import 'package:flutter/material.dart';

import '../app/theme.dart';
import '../services/file_service.dart';
import '../services/git_sync_service.dart';
import '../services/github_oauth_service.dart';
import '../services/language_service.dart';

/// Экран Git-синхронизации: привязка папки проекта к репозиторию GitHub,
/// проверка изменений, скачивание и отправка коммитов.
class GitSyncScreen extends StatefulWidget {
  final String? initialProjectPath;

  const GitSyncScreen({super.key, this.initialProjectPath});

  @override
  State<GitSyncScreen> createState() => _GitSyncScreenState();
}

class _GitSyncScreenState extends State<GitSyncScreen> {
  final _repo = TextEditingController();
  final _branch = TextEditingController();
  final _message = TextEditingController(text: 'Update from XunCode');
  String _localPath = '';
  List<String> _projects = [];
  bool _signedIn = true;
  bool _busy = false;
  String _busyLabel = '';
  GitSyncStatus? _status;
  String? _error;
  double _progress = 0;

  @override
  void initState() {
    super.initState();
    _localPath = widget.initialProjectPath ?? '';
    _load();
  }

  @override
  void dispose() {
    _repo.dispose();
    _branch.dispose();
    _message.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    await FileService.ensureLayout();
    final signed = await GithubOAuthService.isSignedIn();
    final imported = await FileService.listImportedFolders();
    final projects = <String>[];
    try {
      final dir = Directory(FileService.projectsDir);
      if (await dir.exists()) {
        await for (final e in dir.list(followLinks: false)) {
          if (e is Directory) projects.add(e.path);
        }
      }
    } catch (_) {}
    projects.sort();
    for (final p in imported.reversed) {
      if (!projects.contains(p)) projects.insert(0, p);
    }
    String local = _localPath;
    if (local.isEmpty && projects.isNotEmpty) local = projects.first;
    if (!mounted) return;
    setState(() {
      _signedIn = signed;
      _projects = projects;
      _localPath = local;
    });
  }

  Future<String?> _chooseProject() async {
    final lang = LanguageService.of(context, listen: false);
    if (_projects.isEmpty) {
      final picked = await FileService.importFolder();
      if (picked != null) {
        await FileService.rememberImportedFolder(picked);
        await _load();
      }
      return picked;
    }
    return showModalBottomSheet<String>(
      context: context,
      backgroundColor: VscodeTheme.bgSidebar,
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(12),
                child: Text(lang.tr('git.choose_project'),
                    style: const TextStyle(
                        color: VscodeTheme.fgLabel,
                        fontSize: 12,
                        fontWeight: FontWeight.w600)),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final p in _projects)
                      ListTile(
                        dense: true,
                        leading: const Icon(Icons.folder_outlined,
                            size: 18, color: VscodeTheme.accent),
                        title: Text(p.split(Platform.pathSeparator).last,
                            style: const TextStyle(
                                color: VscodeTheme.fg, fontSize: 13)),
                        subtitle: Text(p,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: VscodeTheme.fgMuted, fontSize: 10)),
                        onTap: () => Navigator.pop(ctx, p),
                      ),
                    ListTile(
                      dense: true,
                      leading: const Icon(Icons.folder_open,
                          size: 18, color: VscodeTheme.fgMuted),
                      title: Text(lang.tr('git.pick_other'),
                          style: const TextStyle(
                              color: VscodeTheme.accent, fontSize: 13)),
                      onTap: () async {
                        final picked = await FileService.importFolder();
                        if (picked != null) {
                          await FileService.rememberImportedFolder(picked);
                        }
                        if (ctx.mounted) Navigator.pop(ctx, picked);
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _run(String label, Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = label;
      _error = null;
      if (label != 'scan') _progress = 0;
    });
    try {
      await action();
    } on GitSyncException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyLabel = '';
        });
      }
    }
  }

  Future<void> _check() async {
    final lang = LanguageService.of(context, listen: false);
    if (_repo.text.trim().isEmpty || _localPath.isEmpty) {
      setState(() => _error = lang.tr('git.need_repo_and_folder'));
      return;
    }
    await _run('', () async {
      final res = await GitSyncService.checkStatus(
        repoInput: _repo.text,
        branch: _branch.text.trim().isEmpty ? null : _branch.text.trim(),
        localPath: _localPath,
      );
      if (!mounted) return;
      setState(() => _status = res);
    });
  }

  Future<void> _pull() async {
    if (_repo.text.trim().isEmpty || _localPath.isEmpty) {
      final lang = LanguageService.of(context, listen: false);
      setState(() => _error = lang.tr('git.need_repo_and_folder'));
      return;
    }
    final lang = LanguageService.of(context, listen: false);
    await _run(lang.tr('git.pulling'), () async {
      final res = await GitSyncService.pull(
        repoInput: _repo.text,
        branch: _branch.text.trim().isEmpty ? null : _branch.text.trim(),
        localPath: _localPath,
        onProgress: (done, total) {
          if (mounted && total > 0) {
            setState(() => _progress = done / total);
          }
        },
      );
      if (!mounted) return;
      setState(() => _status = res);
      _snack(lang.tr('git.pull_done'));
    });
  }

  Future<void> _push() async {
    if (_repo.text.trim().isEmpty || _localPath.isEmpty) {
      final lang = LanguageService.of(context, listen: false);
      setState(() => _error = lang.tr('git.need_repo_and_folder'));
      return;
    }
    final lang = LanguageService.of(context, listen: false);
    await _run(lang.tr('git.pushing'), () async {
      final res = await GitSyncService.push(
        repoInput: _repo.text,
        branch: _branch.text.trim().isEmpty ? null : _branch.text.trim(),
        localPath: _localPath,
        message: _message.text,
        onProgress: (done, total) {
          if (mounted && total > 0) {
            setState(() => _progress = done / total);
          }
        },
      );
      if (!mounted) return;
      _snack(res == 'up_to_date'
          ? lang.tr('git.up_to_date')
          : lang.tr('git.push_done', params: {'sha': res.substring(0, 7)}));
      setState(() => _status = null);
    });
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(text),
      backgroundColor: VscodeTheme.accent,
    ));
  }

  Widget _section(String title) => Container(
        color: VscodeTheme.bg,
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        alignment: Alignment.centerLeft,
        child: Text(title.toUpperCase(),
            style: const TextStyle(
                fontSize: 11,
                color: VscodeTheme.fgLabel,
                letterSpacing: 1,
                fontWeight: FontWeight.w600)),
      );

  Widget _field(
    String label,
    TextEditingController ctrl, {
    String? hint,
    String? helper,
  }) {
    return ListTile(
      tileColor: VscodeTheme.bgSidebar,
      dense: true,
      title: Text(label,
          style: const TextStyle(color: VscodeTheme.fg, fontSize: 13)),
      subtitle: TextField(
        controller: ctrl,
        style: const TextStyle(color: VscodeTheme.fg, fontSize: 13),
        decoration: InputDecoration(
          hintText: hint,
          helperText: helper,
          helperMaxLines: 2,
          isDense: true,
          hintStyle:
              const TextStyle(color: VscodeTheme.fgMuted, fontSize: 12),
          helperStyle:
              const TextStyle(color: VscodeTheme.fgMuted, fontSize: 10),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final lang = LanguageService.of(context);
    return Scaffold(
      backgroundColor: VscodeTheme.bg,
      appBar: AppBar(
        title: Text(lang.tr('git.title')),
        backgroundColor: VscodeTheme.bgSidebar,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: VscodeTheme.fgMuted),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: !_signedIn
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  lang.tr('git.signin_required'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: VscodeTheme.fgMuted, fontSize: 13),
                ),
              ),
            )
          : ListView(
              children: [
                _section(lang.tr('git.section.repo')),
                _field(
                  lang.tr('git.repo'),
                  _repo,
                  hint: 'owner/repo',
                  helper: lang.tr('git.repo_hint'),
                ),
                _field(
                  lang.tr('git.branch'),
                  _branch,
                  hint: lang.tr('git.branch_hint'),
                ),
                ListTile(
                  tileColor: VscodeTheme.bgSidebar,
                  dense: true,
                  leading: const Icon(Icons.folder_outlined,
                      size: 18, color: VscodeTheme.accent),
                  title: Text(lang.tr('git.project_folder'),
                      style: const TextStyle(color: VscodeTheme.fg, fontSize: 13)),
                  subtitle: Text(
                    _localPath.isEmpty ? '—' : _localPath,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style:
                        const TextStyle(color: VscodeTheme.fgMuted, fontSize: 10),
                  ),
                  trailing: const Icon(Icons.chevron_right,
                      size: 16, color: VscodeTheme.fgMuted),
                  onTap: _busy
                      ? null
                      : () async {
                          final p = await _chooseProject();
                          if (p != null && mounted) {
                            setState(() {
                              _localPath = p;
                              _status = null;
                            });
                          }
                        },
                ),
                _field(
                  lang.tr('git.commit_message'),
                  _message,
                ),
                if (_busy)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _busyLabel.isEmpty
                              ? lang.tr('common.loading')
                              : _busyLabel,
                          style: const TextStyle(
                              color: VscodeTheme.fgMuted, fontSize: 11),
                        ),
                        const SizedBox(height: 6),
                        LinearProgressIndicator(
                          value: _progress > 0 ? _progress : null,
                          color: VscodeTheme.accent,
                          backgroundColor: VscodeTheme.bgInput,
                          minHeight: 3,
                        ),
                      ],
                    ),
                  ),
                if (_error != null)
                  Container(
                    color: VscodeTheme.bgSidebar,
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
                    child: Row(
                      children: [
                        const Icon(Icons.error_outline,
                            size: 16, color: VscodeTheme.red),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _error!,
                            style: const TextStyle(
                                color: VscodeTheme.red, fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _busy ? null : _check,
                          icon: const Icon(Icons.compare_arrows, size: 16),
                          label: Text(lang.tr('git.check')),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: VscodeTheme.fg,
                            side: const BorderSide(color: VscodeTheme.border),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _busy ? null : _pull,
                          icon: const Icon(Icons.download, size: 16),
                          label: Text(lang.tr('git.pull')),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: VscodeTheme.fg,
                            side: const BorderSide(color: VscodeTheme.border),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: ElevatedButton.icon(
                          onPressed: _busy ? null : _push,
                          icon: const Icon(Icons.upload, size: 16),
                          label: Text(lang.tr('git.push')),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: VscodeTheme.accent,
                            foregroundColor: Colors.white,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (_status != null) ...[
                  _section(lang.tr('git.section.status')),
                  ListTile(
                    tileColor: VscodeTheme.bgSidebar,
                    dense: true,
                    leading: const Icon(Icons.account_tree_outlined,
                        size: 18, color: VscodeTheme.accent),
                    title: Text(
                      _status!.remoteEmpty
                          ? lang.tr('git.remote_empty')
                          : '${_status!.branch} · ${_status!.headSha?.substring(0, 7) ?? ''}',
                      style: const TextStyle(color: VscodeTheme.fg, fontSize: 13),
                    ),
                    subtitle: Text(
                      lang.tr('git.status_summary', params: {
                        'added': _status!.added.length,
                        'modified': _status!.modified.length,
                        'deleted': _status!.deleted.length,
                        'unchanged': _status!.unchanged,
                      }),
                      style: const TextStyle(color: VscodeTheme.fgMuted, fontSize: 11),
                    ),
                  ),
                  _changeGroup(lang.tr('git.added'), _status!.added,
                      const Color(0xFF2E7D32)),
                  _changeGroup(lang.tr('git.modified'), _status!.modified,
                      VscodeTheme.accent),
                  _changeGroup(lang.tr('git.deleted'), _status!.deleted,
                      VscodeTheme.red),
                ],
                const SizedBox(height: 24),
              ],
            ),
    );
  }

  Widget _changeGroup(String title, List<String> files, Color color) {
    if (files.isEmpty) return const SizedBox.shrink();
    final shown = files.take(30).toList();
    return Container(
      color: VscodeTheme.bgSidebar,
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${title.toUpperCase()} (${files.length})',
              style: TextStyle(
                  color: color, fontSize: 10, fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          for (final f in shown)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 1),
              child: Text(f,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      color: VscodeTheme.fgMuted, fontSize: 11.5)),
            ),
          if (files.length > shown.length)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text('+${files.length - shown.length}…',
                  style: const TextStyle(
                      color: VscodeTheme.fgMuted, fontSize: 11)),
            ),
        ],
      ),
    );
  }
}
