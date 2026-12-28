import 'dart:io';

import 'package:flutter/foundation.dart';

/// Платформо-зависимые утилиты и флаги.
///
/// XunCode сейчас ориентирован только на Android: терминал работает через
/// нативное Rust-ядро (PTY + proot + Alpine), файловая система — через
/// app-private и общее хранилище Android.
class PlatformInfo {
  static bool get isAndroid => !kIsWeb && Platform.isAndroid;
  static bool get isMobile => isAndroid;

  /// Человекочитаемое имя платформы.
  static String get label => isAndroid ? 'Android' : Platform.operatingSystem;

  /// Требуется ли на этой платформе Alpine rootfs.
  static bool get needsRootfs => isAndroid;

  /// Поддерживает ли платформа нативные горячие клавиши ОС.
  static bool get supportsNativeShortcuts => isAndroid;

  /// Нужно ли запрашивать MANAGE_EXTERNAL_STORAGE.
  static bool get needsStoragePermission => isAndroid;

  /// Команда для открытия файла/папки в файловом менеджере ОС.
  static String? fileManagerCommand(String path) => null;

  /// Путь к пользовательской директории XunCode в формате ОС.
  static String homeDir() {
    try {
      return Platform.environment['HOME'] ?? Directory.current.path;
    } catch (_) {
      return Directory.current.path;
    }
  }
}
