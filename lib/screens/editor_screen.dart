import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:provider/provider.dart';
import '../app/theme.dart';
import '../models/open_file.dart';
import '../models/settings_model.dart';
import '../models/update_model.dart';
import '../services/completion_service.dart';
import '../services/file_service.dart';
import '../services/language_service.dart';
import '../services/plugin_runtime.dart';
import '../services/editor_bridge.dart';
import '../widgets/activity_bar.dart';
import '../widgets/command_palette.dart';
import '../widgets/editor_home.dart';
import '../widgets/sidebar.dart';
import '../widgets/tab_bar.dart';
import '../widgets/status_bar.dart';
import '../widgets/terminal_panel.dart';
import 'settings_screen.dart';
import 'marketplace_screen.dart';

class EditorScreen extends StatefulWidget {
  const EditorScreen({super.key});

  @override
  State<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends State<EditorScreen> {
  static const double _kTabletBreakpoint = 600;

  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  InAppWebViewController? _webCtrl;
  EditorBridge? _editorBridge;
  ActivityBarItem _activeBar = ActivityBarItem.explorer;
  bool _sidebarVisible = true;
  bool _terminalVisible = false;
  double _terminalHeight = 280;
  String _currentLang = 'plaintext';
  int _line = 1, _col = 1;

  @override
  void dispose() {
    PluginRuntime.instance.detachUi();
    _editorBridge?.dispose();
    _webCtrl?.dispose();
    super.dispose();
  }

  void _onActivityBarSelect(ActivityBarItem item) {
    if (item == ActivityBarItem.settings) {
      Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen()));
      return;
    }
    if (item == ActivityBarItem.extensions) {
      Navigator.push(context, MaterialPageRoute(builder: (_) => const MarketplaceScreen()));
      return;
    }
    setState(() {
      if (_activeBar == item) {
        _sidebarVisible = !_sidebarVisible;
      } else {
        _activeBar = item;
        _sidebarVisible = true;
      }
    });
  }

  void _openFile(String path, String name, String content) {
    final filesModel = context.read<OpenFilesModel>();
    filesModel.open(OpenFile(uri: path, name: name, content: content));
    unawaited(RecentFiles.push(path, name));
    _loadInEditor(content, name, uri: path);
    PluginRuntime.instance.fireFileOpen(path);
    _maybeIndexProject(path);
    final width = MediaQuery.of(context).size.width;
    if (width < _kTabletBreakpoint) {
      if (Navigator.canPop(context)) Navigator.pop(context);
      _scaffoldKey.currentState?.closeDrawer();
      setState(() => _sidebarVisible = false);
    }
  }

  void _maybeIndexProject(String filePath) {
    // Index the projects root once per project. CompletionService is
    // idempotent вЂ” repeated calls with the same root are cheap.
    try {
      final root = FileService.projectsDir;
      if (CompletionService.instance.projectRoot != root) {
        unawaited(CompletionService.instance.indexProject(root));
      }
    } catch (_) {}
  }

  Future<void> _syncActiveFile(OpenFilesModel filesModel) async {
    final active = filesModel.active;
    final activeUri = active?.uri;
    if (activeUri == _loadedUri || _switchingFile) return;
    _switchingFile = true;
    try {
      // Save current editor content back into the previously loaded file.
      final prevUri = _loadedUri;
      if (prevUri != null && _webCtrl != null && _editorReady) {
        try {
          final result = await _webCtrl!.evaluateJavascript(source: 'window.editor.getValue()');
          if (result != null) {
            final content = result is String ? result : result.toString();
            final prev = filesModel.files.where((f) => f.uri == prevUri).toList();
            if (prev.isNotEmpty) {
              final wasDirty = prev.first.isDirty;
              filesModel.updateContent(prevUri, content, dirty: wasDirty);
            }
          }
        } catch (_) {}
      }
      if (active != null) {
        _loadInEditor(active.content, active.name, uri: active.uri);
      } else {
        _loadedUri = null;
      }
    } finally {
      _switchingFile = false;
    }
  }

  void _loadInEditor(String content, String name, {String? uri}) {
    final lang = _detectLang(name);
    setState(() => _currentLang = lang);
    final ctrl = _webCtrl;
    if (ctrl == null || !_editorReady) {
      _pendingEditorContent = content;
      _pendingEditorName = name;
      _loadedUri = uri;
      return;
    }
    _pendingEditorContent = null;
    _pendingEditorName = null;
    _loadedUri = uri;
    ctrl.evaluateJavascript(
      source: 'window.loadFile(${jsonEncode(content)}, ${jsonEncode(lang)}, ${jsonEncode(name)}, ${jsonEncode(uri ?? name)});',
    );
    unawaited(PluginRuntime.instance.notifyActiveFile(name: name, path: uri ?? name, language: lang));
  }

  bool _saving = false;
  bool _editorReady = false;
  // Р•СЃР»Рё С„Р°Р№Р» РѕС‚РєСЂС‹С‚ РґРѕ РіРѕС‚РѕРІРЅРѕСЃС‚Рё WebView (РїРµСЂРµС…РѕРґ СЃ РґРѕРјР°С€РЅРµРіРѕ СЌРєСЂР°РЅР°),
  // РєРѕРЅС‚РµРЅС‚ СЃРѕС…СЂР°РЅСЏРµРј Р·РґРµСЃСЊ Рё Р·Р°РіСЂСѓР¶Р°РµРј РІ onLoadStop.
  String? _pendingEditorContent;
  String? _pendingEditorName;
  String? _loadedUri;
  bool _switchingFile = false;

  Future<void> _saveActive() async {
    if (_saving) return; // РЅРµ РґР°С‘Рј Р°РІС‚РѕСЃРѕС…СЂР°РЅРµРЅРёСЋ РєРѕРїРёС‚СЊСЃСЏ РѕС‡РµСЂРµРґСЊСЋ РїСЂРё РЅР°Р±РѕСЂРµ
    _saving = true;
    try {
      final filesModel = context.read<OpenFilesModel>();
      final active = filesModel.active;
      if (active == null) return;
      final result = await _webCtrl?.evaluateJavascript(source: 'window.editor.getValue()');
      if (result == null) return;
      final content = result is String ? result : result.toString();
      await FileService.saveFile(active.uri, content);
      filesModel.updateContent(active.uri, content, dirty: false);
      PluginRuntime.instance.fireSave(active.uri);
    } finally {
      _saving = false;
    }
  }


  void _toggleTerminal() => setState(() => _terminalVisible = !_terminalVisible);

  @override
  Widget build(BuildContext context) {
    final filesModel = context.watch<OpenFilesModel>();
    final settings = context.watch<SettingsModel>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _syncActiveFile(filesModel);
      }
    });

    return LayoutBuilder(
      builder: (ctx, constraints) {
        final isTablet = constraints.maxWidth >= _kTabletBreakpoint;
        return Scaffold(
          key: _scaffoldKey,
          backgroundColor: VscodeTheme.bg,
          resizeToAvoidBottomInset: true,
          drawer: isTablet
              ? null
              : _PhoneDrawer(
                  activePanel: _activeBar.name,
                  filesModel: filesModel,
                  onFileOpen: _openFile,
                ),
          body: SafeArea(
            child: filesModel.active == null
                // Р‘РµР· РѕС‚РєСЂС‹С‚С‹С… С„Р°Р№Р»РѕРІ РїРѕРєР°Р·С‹РІР°РµРј СЃС‚Р°СЂС‚РѕРІРѕРµ РјРµРЅСЋ,
                // Р° РЅРµ РїРѕР»РѕС‚РЅРѕ СЂРµРґР°РєС‚РѕСЂР°.
                ? EditorHome(
                    onOpenFile: _openFile,
                    onImportFile: _pickAndOpenFile,
                  )
                : Column(
                    children: [
                      Expanded(
                        child: isTablet
                            ? _buildTabletLayout(filesModel, settings)
                            : _buildPhoneLayout(filesModel, settings),
                      ),
                    ],
                  ),
          ),
          bottomNavigationBar: isTablet ? null : _buildPhoneNav(),
        );
      },
    );
  }

  Future<void> _pickAndOpenFile() async {
    final f = await FileService.importFile();
    if (f != null) _openFile(f['path']!, f['name']!, f['content']!);
  }


  Widget _buildTabletLayout(OpenFilesModel filesModel, SettingsModel settings) {
    final isLandscape = MediaQuery.of(context).size.width >
        MediaQuery.of(context).size.height;
    return Column(
      children: [
        Expanded(
          child: Row(
            children: [
              ActivityBar(selected: _activeBar, onSelect: _onActivityBarSelect,
                  settingsBadge: context.watch<UpdateModel>().hasSoftBadge),
              Expanded(
                child: Stack(
                  children: [
                    Column(
                      children: [
                        EditorTabBar(model: filesModel),
                        Expanded(
                          child: Column(
                            children: [
                              Expanded(child: _buildEditor(settings)),
                              if (_terminalVisible)
                                SizedBox(
                                  height: _terminalHeight,
                                  child: TerminalPanel(
                                    onClose: _toggleTerminal,
                                    onHeightDrag: (dy) => setState(() {
                                      _terminalHeight =
                                          (_terminalHeight - dy).clamp(140.0, 560.0);
                                    }),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (_sidebarVisible)
                      Positioned(
                        left: 0, top: 0, bottom: 0,
                        child: Row(
                          children: [
                            Sidebar(
                              activePanel: _activeBar.name,
                              filesModel: filesModel,
                              onFileOpen: _openFile,
                            ),
                            GestureDetector(
                              onTap: () => setState(() => _sidebarVisible = false),
                              child: Container(
                                width: isLandscape ? 40 : 0,
                                color: Colors.transparent,
                              ),
                            ),
                          ],
                        ),
                      ),
                    Positioned(
                      right: 12, bottom: 12,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          FloatingActionButton.small(
                            heroTag: 'tablet-find',
                            backgroundColor: VscodeTheme.bgInput,
                            foregroundColor: VscodeTheme.fg,
                            tooltip: 'Поиск',
                            onPressed: _showFindSheet,
                            child: const Icon(Icons.search, size: 18),
                          ),
                          const SizedBox(height: 8),
                          FloatingActionButton.small(
                            heroTag: 'tablet-cmd',
                            backgroundColor: VscodeTheme.bgInput,
                            foregroundColor: VscodeTheme.accent,
                            tooltip: LanguageService.of(context).tr('editor.plugin_commands'),
                            onPressed: () => showPluginCommandPalette(context),
                            child: const Icon(Icons.bolt_outlined, size: 18),
                          ),
                          const SizedBox(height: 8),
                          FloatingActionButton.small(
                            heroTag: 'tablet-term',
                            backgroundColor: VscodeTheme.bgInput,
                            foregroundColor: VscodeTheme.accent,
                            tooltip: LanguageService.of(context).tr('editor.toggle_terminal'),
                            onPressed: _toggleTerminal,
                            child: const Icon(Icons.terminal, size: 18),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        VscodeStatusBar(
          fileName: filesModel.active?.name ?? '',
          language: _currentLang,
          line: _line,
          col: _col,
          onLangTap: _pickLanguage,
          engineLabel: settings.editorEngine == 'codemirror' ? 'CM6' : 'Monaco',
        ),
      ],
    );
  }

  Future<void> _insertToEditor(String text) async {
    final b = _editorBridge;
    if (b == null) return;
    await b.insertText(text);
  }

  Future<void> _pickLanguage() async {
    const langs = <String>['plaintext','dart','javascript','typescript','json','html','css','python','java','kotlin','cpp','c','rust','go','php','sql','xml','yaml','markdown','shell'];
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: VscodeTheme.bgSidebar,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('\u042f\u0437\u044b\u043a', style: TextStyle(color: VscodeTheme.fg, fontSize: 14, fontWeight: FontWeight.w600)),
            ),
            for (final l in langs)
              ListTile(
                dense: true,
                title: Text(l, style: const TextStyle(color: VscodeTheme.fg, fontSize: 13)),
                trailing: l == _currentLang ? const Icon(Icons.check, color: VscodeTheme.accent, size: 16) : null,
                onTap: () => Navigator.pop(ctx, l),
              ),
          ],
        ),
      ),
    );
    if (picked == null || picked == _currentLang) return;
    setState(() => _currentLang = picked);
    await _editorBridge?.setLanguage(picked);
  }

  Future<void> _showFindSheet() async {
    final findCtrl = TextEditingController();
    final replaceCtrl = TextEditingController();
    final lineCtrl = TextEditingController();
    bool caseSensitive = false;
    bool wholeWord = false;
    bool useRegex = false;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: VscodeTheme.bgSidebar,
      builder: (ctx) {
        return StatefulBuilder(builder: (ctx, setModalState) {
          final bottom = MediaQuery.of(ctx).viewInsets.bottom;
          return Padding(
            padding: EdgeInsets.fromLTRB(16, 16, 16, bottom + 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('\u041f\u043e\u0438\u0441\u043a \u0438 \u0437\u0430\u043c\u0435\u043d\u0430', style: TextStyle(color: VscodeTheme.fg, fontSize: 14, fontWeight: FontWeight.w600)),
                const SizedBox(height: 12),
                TextField(
                  controller: findCtrl,
                  style: const TextStyle(color: VscodeTheme.fg, fontSize: 13),
                  decoration: const InputDecoration(hintText: '\u041d\u0430\u0439\u0442\u0438'),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: replaceCtrl,
                  style: const TextStyle(color: VscodeTheme.fg, fontSize: 13),
                  decoration: const InputDecoration(hintText: '\u0417\u0430\u043c\u0435\u043d\u0438\u0442\u044c \u043d\u0430'),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilterChip(
                      label: const Text('Aa', style: TextStyle(fontSize: 12)),
                      selected: caseSensitive,
                      onSelected: (v) => setModalState(() => caseSensitive = v),
                      visualDensity: VisualDensity.compact,
                    ),
                    FilterChip(
                      label: const Text('[]', style: TextStyle(fontSize: 12)),
                      selected: wholeWord,
                      onSelected: (v) => setModalState(() => wholeWord = v),
                      visualDensity: VisualDensity.compact,
                    ),
                    FilterChip(
                      label: const Text('.*', style: TextStyle(fontSize: 12)),
                      selected: useRegex,
                      onSelected: (v) => setModalState(() => useRegex = v),
                      visualDensity: VisualDensity.compact,
                    ),
                    const Text('\u0420\u0435\u0433\u0438\u0441\u0442\u0440 / \u0441\u043b\u043e\u0432\u043e / regex', style: TextStyle(color: VscodeTheme.fgMuted, fontSize: 12)),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    ElevatedButton(onPressed: () async { await _editorBridge?.findNext(findCtrl.text, caseSensitive: caseSensitive, wholeWord: wholeWord, regex: useRegex); }, child: const Text('\u041d\u0430\u0439\u0442\u0438')),
                    ElevatedButton(onPressed: () async { await _editorBridge?.replaceNext(findCtrl.text, replaceCtrl.text, caseSensitive: caseSensitive, wholeWord: wholeWord, regex: useRegex); }, child: const Text('\u0417\u0430\u043c\u0435\u043d\u0438\u0442\u044c')),
                    ElevatedButton(onPressed: () async {
                      final n = await _editorBridge?.replaceAll(findCtrl.text, replaceCtrl.text, caseSensitive: caseSensitive, wholeWord: wholeWord, regex: useRegex) ?? 0;
                      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('\u0417\u0430\u043c\u0435\u043d\u0435\u043d\u043e: $n')));
                    }, child: const Text('\u0417\u0430\u043c\u0435\u043d\u0438\u0442\u044c \u0432\u0441\u0451')),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: lineCtrl,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(color: VscodeTheme.fg, fontSize: 13),
                        decoration: const InputDecoration(hintText: '\u0421\u0442\u0440\u043e\u043a\u0430'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    ElevatedButton(
                      onPressed: () async {
                        final line = int.tryParse(lineCtrl.text.trim());
                        if (line != null) await _editorBridge?.goToLine(line);
                      },
                      child: const Text('\u041f\u0435\u0440\u0435\u0439\u0442\u0438'),
                    ),
                  ],
                ),
              ],
            ),
          );
        });
      },
    );
  }

  Widget _buildQuickActionBar() {
    Widget btn(IconData icon, String tip, VoidCallback onTap) {
      return IconButton(
        icon: Icon(icon, size: 18, color: VscodeTheme.fgMuted),
        tooltip: tip,
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        constraints: const BoxConstraints(minWidth: 36, minHeight: 34),
        onPressed: onTap,
      );
    }
    return Container(
      height: 36,
      decoration: const BoxDecoration(
        color: VscodeTheme.bgSidebar,
        border: Border(top: BorderSide(color: VscodeTheme.border)),
      ),
      child: Row(
        children: [
          btn(Icons.undo, 'Отменить', () => _editorBridge?.undo()),
          btn(Icons.redo, 'Повторить', () => _editorBridge?.redo()),
          btn(Icons.search, 'Поиск', _showFindSheet),
          btn(Icons.save_outlined, 'Сохранить', _saveActive),
          const Spacer(),
          btn(Icons.bolt_outlined, 'Команды плагинов', () => showPluginCommandPalette(context)),
        ],
      ),
    );
  }

  Widget _buildQuickSymbolBar() {
    const keys = ['Tab', '{', '}', '(', ')', '[', ']', ';', ':', '=', '"', "'", '<', '>', '/', '\\', '|', '&'];
    return Container(
      height: 36,
      decoration: const BoxDecoration(
        color: VscodeTheme.bgSidebar,
        border: Border(top: BorderSide(color: VscodeTheme.border)),
      ),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        itemCount: keys.length,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (_, i) {
          final k = keys[i];
          return Center(
            child: InkWell(
              borderRadius: BorderRadius.circular(4),
              onTap: () {
                if (k == 'Tab') {
                  _insertToEditor('  ');
                } else {
                  _insertToEditor(k);
                }
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: VscodeTheme.bgInput,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: VscodeTheme.border),
                ),
                child: Text(k, style: const TextStyle(color: VscodeTheme.fg, fontSize: 12, fontFamily: 'monospace')),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildPhoneLayout(OpenFilesModel filesModel, SettingsModel settings) {
    return Column(
      children: [
        EditorTabBar(model: filesModel),
        Expanded(
          child: Stack(
            children: [
              _buildEditor(settings),
              Positioned(
                right: 12, bottom: 72,
                child: FloatingActionButton.small(
                  heroTag: 'phone-find',
                  backgroundColor: VscodeTheme.bgInput,
                  foregroundColor: VscodeTheme.fg,
                  tooltip: 'Поиск',
                  onPressed: _showFindSheet,
                  child: const Icon(Icons.search, size: 16),
                ),
              ),
              Positioned(
                right: 12, bottom: 24,
                child: FloatingActionButton.small(
                  heroTag: 'phone-cmd',
                  backgroundColor: VscodeTheme.bgInput,
                  foregroundColor: VscodeTheme.accent,
                  tooltip: LanguageService.of(context).tr('editor.plugin_commands'),
                  onPressed: () => showPluginCommandPalette(context),
                  child: const Icon(Icons.bolt_outlined, size: 16),
                ),
              ),
              Positioned(
                left: 0, right: 0, bottom: 0,
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onVerticalDragUpdate: (d) {
                    if ((d.primaryDelta ?? 0) < -8 && !_terminalVisible) {
                      _openTerminalSheet();
                    }
                  },
                  child: Container(
                    height: 14,
                    alignment: Alignment.center,
                    child: Container(
                      width: 36, height: 3,
                      decoration: BoxDecoration(
                        color: VscodeTheme.fgMuted.withOpacity(0.5),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        _buildQuickActionBar(),
        _buildQuickSymbolBar(),
        VscodeStatusBar(
          fileName: filesModel.active?.name ?? '',
          language: _currentLang,
          line: _line,
          col: _col,
          onLangTap: _pickLanguage,
          engineLabel: settings.editorEngine == 'codemirror' ? 'CM6' : 'Monaco',
        ),
      ],
    );
  }

  Widget _buildPhoneNav() {
    final lang = LanguageService.of(context);
    final hasUpdateBadge = context.watch<UpdateModel>().hasSoftBadge;
    return BottomNavigationBar(
      backgroundColor: VscodeTheme.bgSidebar,
      selectedItemColor: VscodeTheme.accent,
      unselectedItemColor: VscodeTheme.fgMuted,
      type: BottomNavigationBarType.fixed,
      currentIndex: 0,
      onTap: (i) {
        switch (i) {
          case 0:
            setState(() => _activeBar = ActivityBarItem.explorer);
            _scaffoldKey.currentState?.openDrawer();
            break;
          case 1:
            setState(() => _activeBar = ActivityBarItem.search);
            _scaffoldKey.currentState?.openDrawer();
            break;
          case 2:
            _openTerminalSheet();
            break;
          case 3:
            Navigator.push(context,
              MaterialPageRoute(builder: (_) => const MarketplaceScreen()));
            break;
          case 4:
            Navigator.push(context,
              MaterialPageRoute(builder: (_) => const SettingsScreen()));
            break;
        }
      },
      items: [
        BottomNavigationBarItem(icon: const Icon(Icons.folder_outlined, size: 20), label: lang.tr('nav.files')),
        BottomNavigationBarItem(icon: const Icon(Icons.search, size: 20), label: lang.tr('nav.search')),
        BottomNavigationBarItem(icon: const Icon(Icons.terminal, size: 20), label: lang.tr('nav.terminal')),
        BottomNavigationBarItem(icon: const Icon(Icons.extension_outlined, size: 20), label: lang.tr('nav.plugins')),
        BottomNavigationBarItem(
            icon: _settingsNavIcon(hasUpdateBadge), label: lang.tr('nav.settings')),
      ],
    );
  }

  /// РЁРµСЃС‚РµСЂС‘РЅРєР° СЃ РєСЂР°СЃРЅС‹Рј РѕРіРѕРЅСЊРєРѕРј, РєРѕРіРґР° РґРѕСЃС‚СѓРїРЅРѕ РѕР±РЅРѕРІР»РµРЅРёРµ.
  Widget _settingsNavIcon(bool badge) {
    final icon = const Icon(Icons.settings_outlined, size: 20);
    if (!badge) return icon;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        icon,
        Positioned(
          right: -5,
          top: -2,
          child: Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: Colors.red.shade600,
              shape: BoxShape.circle,
            ),
          ),
        ),
      ],
    );
  }

  void _openTerminalSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: VscodeTheme.bgPanel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(8)),
      ),
      builder: (sheetCtx) {
        final bottomInset = MediaQuery.of(sheetCtx).viewInsets.bottom;
        return Padding(
          padding: EdgeInsets.only(bottom: bottomInset),
          child: DraggableScrollableSheet(
            initialChildSize: 0.55,
            minChildSize: 0.25,
            maxChildSize: 0.92,
            expand: false,
            builder: (_, __) => TerminalPanel(
              onClose: () => Navigator.maybePop(sheetCtx),
            ),
          ),
        );
      },
    );
  }

  Widget _buildEditor(SettingsModel settings) {
    final initialFile = settings.editorEngine == 'codemirror'
        ? 'assets/editor_codemirror.html'
        : 'assets/editor.html';
    return RepaintBoundary(
      child: InAppWebView(
        initialFile: initialFile,
        initialSettings: InAppWebViewSettings(
          javaScriptEnabled: true,
          allowFileAccessFromFileURLs: true,
          allowUniversalAccessFromFileURLs: true,
          supportZoom: false,
          transparentBackground: true,
          cacheEnabled: true,
          cacheMode: CacheMode.LOAD_DEFAULT,
          // Р’РђР–РќРћ: useHybridComposition РќР• РІРєР»СЋС‡Р°С‚СЊ вЂ” РІ СЌС‚РѕРј СЂРµР¶РёРјРµ Сѓ
          // inappwebview РєР»Р°РІРёР°С‚СѓСЂР° РїРµСЂРµСЃС‚Р°С‘С‚ РѕС‚РєСЂС‹РІР°С‚СЊСЃСЏ РїРѕ С‚Р°РїСѓ.
        ),
        onWebViewCreated: (ctrl) {
          _webCtrl = ctrl;
          _editorBridge = EditorBridge(ctrl, () => _currentLang);
          _registerHandlers(ctrl, settings);
        },
        onLoadStop: (ctrl, _) async {
          await _applySettings(settings);
          _editorReady = true;
          // Р—Р°РіСЂСѓР¶Р°РµРј С„Р°Р№Р», РєРѕС‚РѕСЂС‹Р№ РѕС‚РєСЂС‹Р»Рё РґРѕ РіРѕС‚РѕРІРЅРѕСЃС‚Рё WebView, Р»РёР±Рѕ
          // С‚РµРєСѓС‰РёР№ Р°РєС‚РёРІРЅС‹Р№ С„Р°Р№Р» (РЅР° СЃР»СѓС‡Р°Р№ РїРµСЂРµСЃРѕР·РґР°РЅРёСЏ WebView).
          final pendingContent = _pendingEditorContent;
          final pendingName = _pendingEditorName;
          _pendingEditorContent = null;
          _pendingEditorName = null;
          if (pendingContent != null && pendingName != null) {
            _loadInEditor(pendingContent, pendingName, uri: _loadedUri);
          } else {
            final active = context.read<OpenFilesModel>().active;
            if (active != null) {
              _loadInEditor(active.content, active.name, uri: active.uri);
            }
          }
          if (_editorBridge != null) {
            PluginRuntime.instance.attachEditor(_editorBridge!);
            PluginRuntime.instance.attachUi((msg, {bool isError = false}) {
              if (!mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text(msg),
                backgroundColor: isError ? VscodeTheme.red : VscodeTheme.accent,
              ));
            });
            PluginRuntime.instance.attachOpenFile((path) async {
              final r = await FileService.readFile(path);
              if (r != null && mounted) {
                _openFile(r['path']!, r['name']!, r['content']!);
              }
            });
            PluginRuntime.instance.attachInputBox((title, placeholder, value) async {
              if (!mounted) return null;
              return _showPluginInputBox(title, placeholder, value);
            });
            PluginRuntime.instance.attachQuickPick((items, title) async {
              if (!mounted) return null;
              return _showPluginQuickPick(items, title);
            });
            unawaited(PluginRuntime.instance.activateInstalled());
          }
        },
      ),
    );
  }

  void _registerHandlers(InAppWebViewController ctrl, SettingsModel settings) {
    ctrl.addJavaScriptHandler(
      handlerName: 'onEditorEngineError',
      callback: (args) async {
        if (!mounted) return;
        if (settings.editorEngine != 'codemirror') return;
        await settings.set('editor.engine', 'monaco');
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Ошибка CodeMirror 6 — переключено на Monaco')),
        );
      },
    );
    ctrl.addJavaScriptHandler(
      handlerName: 'onCursorChange',
      callback: (args) {
        if (!mounted) return;
        if (args.length >= 2) {
          final line = args[0] is int ? args[0] : (args[0] as num).toInt();
          final col = args[1] is int ? args[1] : (args[1] as num).toInt();
          setState(() {
            _line = line;
            _col = col;
          });
          PluginRuntime.instance.fireCursorMove(line, col);
        }
      },
    );
    ctrl.addJavaScriptHandler(
      handlerName: 'onSelectionChange',
      callback: (_) {},
    );
    ctrl.addJavaScriptHandler(
      handlerName: 'onContentChange',
      callback: (args) {
        final filesModel = context.read<OpenFilesModel>();
        final active = filesModel.active;
        final content = args.isNotEmpty ? args[0]?.toString() ?? '' : null;
        if (active != null) {
          if (content != null) {
            filesModel.updateContent(active.uri, content, dirty: true);
          } else {
            filesModel.markDirty(active.uri);
          }
        }
        PluginRuntime.instance.fireEditorChange(content ?? '');
        if (settings.autoSave == 'afterDelay') {
          Future.delayed(const Duration(seconds: 1), _saveActive);
        }
      },
    );
    ctrl.addJavaScriptHandler(
      handlerName: 'saveFile',
      callback: (args) async {
        if (args.length < 2) return;
        final uri = args[0]?.toString() ?? '';
        final content = args[1]?.toString() ?? '';
        await FileService.saveFile(uri, content);
        if (mounted) {
          final filesModel = context.read<OpenFilesModel>();
          filesModel.updateContent(uri, content, dirty: false);
        }
        PluginRuntime.instance.fireSave(uri);
      },
    );
    ctrl.addJavaScriptHandler(
      handlerName: 'getCompletions',
      callback: (args) async {
        if (!settings.completionEnabled) return const [];
        final params = args.isNotEmpty && args.first is Map
            ? Map<String, dynamic>.from(args.first as Map)
            : const <String, dynamic>{};
        final lang = (params['language'] ?? 'plaintext').toString();
        final prefix = (params['prefix'] ?? '').toString();
        final path = (params['path'] ?? '').toString();
        final maxItems = params['maxItems'] is num
            ? (params['maxItems'] as num).toInt()
            : settings.completionMaxItems;
        try {
          final items = await CompletionService.instance.suggest(
            language: lang,
            prefix: prefix,
            currentFilePath: path.isEmpty ? null : path,
            maxItems: maxItems,
          );
          return items;
        } catch (_) {
          return const [];
        }
      },
    );
  }

  Future<void> _applySettings(SettingsModel s) async {
    final payload = jsonEncode({
      'fontSize': s.fontSize,
      'fontFamily': s.fontFamily,
      'tabSize': s.tabSize,
      'wordWrap': s.wordWrap ? 'on' : 'off',
      'theme': s.editorTheme,
    });
    await _webCtrl?.evaluateJavascript(source: 'window.applySettings && window.applySettings($payload);');
    final completionPayload = jsonEncode({
      'enabled': s.completionEnabled,
      'delayMs': s.completionDelayMs,
      'maxItems': s.completionMaxItems,
    });
    await _webCtrl?.evaluateJavascript(
      source: 'window.applyCompletionSettings && window.applyCompletionSettings($completionPayload);',
    );
  }

  Future<String?> _showPluginInputBox(String? title, String? placeholder, String? value) {
    final ctrl = TextEditingController(text: value ?? '');
    final lang = LanguageService.of(context, listen: false);
    return showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: VscodeTheme.bgSidebar,
        title: Text(title ?? lang.tr('editor.input'),
          style: const TextStyle(color: VscodeTheme.fg, fontSize: 14)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: const TextStyle(color: VscodeTheme.fg, fontSize: 13),
          decoration: InputDecoration(
            hintText: placeholder ?? '',
            hintStyle: const TextStyle(color: VscodeTheme.fgMuted, fontSize: 12),
          ),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, null), child: Text(lang.tr('common.cancel'))),
          TextButton(
            onPressed: () => Navigator.pop(context, ctrl.text),
            child: Text(lang.tr('common.ok'), style: const TextStyle(color: VscodeTheme.accent)),
          ),
        ],
      ),
    );
  }

  Future<String?> _showPluginQuickPick(List<String> items, String? title) {
    final lang = LanguageService.of(context, listen: false);
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: VscodeTheme.bgSidebar,
      builder: (_) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.75,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (title != null && title.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(title.toUpperCase(),
                        style: const TextStyle(color: VscodeTheme.fgLabel,
                          fontSize: 11, letterSpacing: 1, fontWeight: FontWeight.w600)),
                    ),
                  ),
                ...items.map((it) => ListTile(
                      dense: true,
                      title: Text(it, style: const TextStyle(color: VscodeTheme.fg, fontSize: 13)),
                      onTap: () => Navigator.pop(context, it),
                    )),
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.close, size: 16, color: VscodeTheme.fgMuted),
                  title: Text(lang.tr('common.cancel'),
                      style: const TextStyle(color: VscodeTheme.fgMuted, fontSize: 12)),
                  onTap: () => Navigator.pop(context, null),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _detectLang(String name) {
    final ext = name.split('.').last.toLowerCase();
    const map = {
      'js': 'javascript', 'ts': 'typescript', 'jsx': 'javascript', 'tsx': 'typescript',
      'mjs': 'javascript', 'cjs': 'javascript',
      'py': 'python', 'kt': 'kotlin', 'kts': 'kotlin',
      'java': 'java', 'dart': 'dart', 'go': 'go',
      'rs': 'rust', 'c': 'c', 'cpp': 'cpp', 'h': 'cpp', 'hpp': 'cpp', 'cs': 'csharp',
      'html': 'html', 'htm': 'html', 'css': 'css', 'scss': 'scss', 'sass': 'sass',
      'json': 'json', 'yaml': 'yaml', 'yml': 'yaml', 'md': 'markdown', 'sh': 'shell',
      'bash': 'shell', 'zsh': 'shell', 'fish': 'shell',
      'xml': 'xml', 'php': 'php', 'rb': 'ruby', 'swift': 'swift',
      'sql': 'sql', 'r': 'r', 'lua': 'lua', 'dockerfile': 'dockerfile',
      'makefile': 'makefile', 'cmake': 'cmake', 'ini': 'ini', 'toml': 'toml',
      'vue': 'vue', 'svelte': 'svelte',
    };
    return map[ext] ?? 'plaintext';
  }
}

class _PhoneDrawer extends StatelessWidget {
  final String activePanel;
  final OpenFilesModel filesModel;
  final void Function(String path, String name, String content) onFileOpen;

  const _PhoneDrawer({
    required this.activePanel,
    required this.filesModel,
    required this.onFileOpen,
  });

  @override
  Widget build(BuildContext context) {
    return Drawer(
      backgroundColor: VscodeTheme.bgSidebar,
      width: 280,
      child: SafeArea(
        child: Sidebar(
          activePanel: activePanel,
          filesModel: filesModel,
          onFileOpen: (path, name, content) {
            onFileOpen(path, name, content);
          },
        ),
      ),
    );
  }
}

