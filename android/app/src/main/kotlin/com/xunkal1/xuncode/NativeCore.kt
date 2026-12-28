package com.xunkal1.xuncode

/**
 * JNI-мост к Rust-ядру (`libxuncode_core.so`) для файловых операций, поиска по
 * workspace и распаковки архивов. Единственная точка входа — `nativeInvoke`:
 * метод и JSON-аргументы передаются в Rust, ответ приходит JSON-конвертом
 * `{"ok":true,"result":...}` / `{"ok":false,"error":"..."}`.
 */
object NativeCore {
    init {
        System.loadLibrary("xuncode_core")
    }

    external fun nativeInvoke(method: String, argsJson: String): String
}
