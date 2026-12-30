import 'package:flutter/material.dart';
import '../app/theme.dart';
import '../services/language_service.dart';

class VscodeStatusBar extends StatelessWidget {
  final String fileName;
  final String language;
  final int line;
  final int col;
  final VoidCallback onLangTap;
  final String? engineLabel;

  const VscodeStatusBar({
    super.key,
    required this.fileName,
    required this.language,
    required this.line,
    required this.col,
    required this.onLangTap,
    this.engineLabel,
  });

  @override
  Widget build(BuildContext context) {
    final lang = LanguageService.of(context);
    return LayoutBuilder(
      builder: (context, box) {
        final unit = MediaQuery.textScalerOf(context).scale(11);
        final wide = box.maxWidth >= unit * 52;
        return Material(
          color: VscodeTheme.statusBg,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                if (wide)
                  Expanded(
                    flex: 3,
                    child: _label(
                      fileName.isEmpty ? lang.tr('app.no_file_open') : fileName,
                    ),
                  ),
                Expanded(
                  flex: 3,
                  child: _label(
                    lang.tr(
                      'status.line_col',
                      params: {'line': line, 'col': col},
                    ),
                  ),
                ),
                Flexible(
                  flex: 2,
                  child: InkWell(
                    onTap: onLangTap,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 7),
                      child: _label(language, color: VscodeTheme.fgVariable),
                    ),
                  ),
                ),
                if (wide && engineLabel != null) _label(engineLabel!),
                if (wide) _label(lang.tr('status.encoding')),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _label(String text, {Color color = VscodeTheme.fgLabel}) => Padding(
    padding: const EdgeInsets.only(right: 10),
    child: Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(color: color, fontSize: 11),
    ),
  );
}
