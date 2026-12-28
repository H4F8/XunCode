package com.xunkal1.xuncode

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import java.util.concurrent.ConcurrentHashMap

/**
 * JNI-мост к нативному Rust-ядру терминала (`libxuncode_core.so`).
 *
 * Сессии (PRoot + Alpine и ограниченный `/system/bin/sh`) живут в Rust:
 * настоящий PTY, неблокирующее чтение сырых байт, инкрементальный UTF-8
 * декодер и корректный resize через TIOCSWINSZ/SIGWINCH.
 *
 * Rust вызывает [onOutput]/[onExit] из своих потоков, поэтому все обращения
 * к EventChannel.EventSink перебрасываются в главный looper.
 */
object NativeTerminal {
    init {
        System.loadLibrary("xuncode_core")
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val sinks = ConcurrentHashMap<String, EventChannel.EventSink>()

    external fun nativeInit()
    external fun nativeCreateProot(
        id: String,
        rootfs: String,
        shared: String,
        proot: String,
        loader: String,
        loader32: String,
        internalTmp: String,
        prootTmp: String,
        cols: Int,
        rows: Int,
    ): Int
    external fun nativeCreateShell(
        id: String,
        shell: String,
        home: String,
        cols: Int,
        rows: Int,
    ): Int
    external fun nativeWrite(id: String, data: String): Boolean
    external fun nativeResize(id: String, cols: Int, rows: Int): Boolean
    external fun nativeKill(id: String): Boolean
    external fun nativeKillAll()
    external fun nativeLastError(): String

    /** Регистрирует JNI-callback; вызывать один раз после загрузки библиотеки. */
    fun init() {
        nativeInit()
    }

    fun attachSink(id: String, sink: EventChannel.EventSink) {
        sinks[id] = sink
    }

    fun detachSink(id: String) {
        sinks.remove(id)
    }

    /**
     * Вызывается из Rust при поступлении вывода PTY. Метод не статический,
     * JNI держит глобальную ссылку на singleton `NativeTerminal.INSTANCE`.
     */
    fun onOutput(id: String, data: String) {
        val sink = sinks[id] ?: return
        mainHandler.post { runCatching { sink.success(data) } }
    }

    /** Вызывается из Rust при завершении процесса сессии. */
    fun onExit(id: String, code: Int) {
        val sink = sinks.remove(id) ?: return
        mainHandler.post { runCatching { sink.endOfStream() } }
    }
}
