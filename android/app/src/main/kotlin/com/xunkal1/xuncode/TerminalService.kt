package com.xunkal1.xuncode

import android.content.Context
import android.os.Environment
import io.flutter.plugin.common.EventChannel
import java.io.File

/**
 * TerminalService — управление терминальными сессиями через нативное
 * Rust-ядро (`libxuncode_core.so`, JNI-класс [NativeTerminal]).
 *
 * Раньше сессии поднимались через AXS + Kotlin-обвязку с BufferedReader и
 * Thread.sleep(300): это давало лаги и не работало с полноэкранными
 * программами. Теперь Rust открывает настоящий PTY, сам запускает PRoot или
 * `/system/bin/sh`, а Kotlin отвечает только за пути/файлы и мост событий.
 */
class TerminalService(private val appContext: Context) {

    /** Внешняя app-data директория для пользовательских файлов/плагинов. */
    fun appDataDir(): File {
        val ext = appContext.getExternalFilesDir(null) ?: appContext.filesDir
        if (!ext.exists()) ext.mkdirs()
        return ext
    }

    /** Внутреннее app-private хранилище (filesDir) — поддерживает симлинки. */
    fun internalFilesDir(): File {
        val d = appContext.filesDir
        if (!d.exists()) d.mkdirs()
        return d
    }

    fun internalTmpDir(): File {
        val d = File(internalFilesDir(), "tmp")
        if (!d.exists()) d.mkdirs()
        return d
    }

    fun prootTmpDir(): File {
        val d = File(internalTmpDir(), "proot-tmp")
        if (!d.exists()) d.mkdirs()
        return d
    }

    fun sharedDir(): File {
        val external = Environment.getExternalStorageDirectory()
        val preferred = File(external, "Shared/XunCode")
        if (canWriteTo(preferred)) return preferred
        val fallback = File(appContext.getExternalFilesDir(null), "Shared/XunCode")
        if (!fallback.exists()) fallback.mkdirs()
        return fallback
    }

    private fun canWriteTo(dir: File): Boolean {
        return try {
            if (!dir.exists() && !dir.mkdirs()) return false
            val probe = File(dir, ".xc-write-probe")
            probe.writeText("ok")
            probe.delete()
            true
        } catch (_: Throwable) { false }
    }

    fun rootfsDir(): File {
        val d = File(internalFilesDir(), "rootfs")
        if (!d.exists()) d.mkdirs()
        return d
    }

    /** Путь к libproot.so (реальный PRoot) из jniLibs (nativeLibraryDir). */
    fun prootBinary(): File =
        File(appContext.applicationInfo.nativeLibraryDir, "libproot.so")

    /** 64-битный загрузчик PRoot. */
    fun prootLoader(): File =
        File(appContext.applicationInfo.nativeLibraryDir, "libloader.so")

    /** 32-битный загрузчик PRoot (для запуска 32-битных гостевых бинарников). */
    fun prootLoader32(): File =
        File(appContext.applicationInfo.nativeLibraryDir, "libloader32.so")

    fun create(id: String, cols: Int, rows: Int, sink: EventChannel.EventSink): String {
        kill(id)
        NativeTerminal.attachSink(id, sink)

        val proot = prootBinary()
        val loader = prootLoader()
        if (!proot.exists() || proot.length() == 0L) {
            NativeTerminal.detachSink(id)
            return "[terminal] proot binary missing from APK\n"
        }
        if (!loader.exists() || loader.length() == 0L) {
            NativeTerminal.detachSink(id)
            return "[terminal] proot loader missing from APK\n"
        }
        if (!isInstalled()) {
            NativeTerminal.detachSink(id)
            return "[terminal] Alpine rootfs not installed yet\n"
        }

        val loader32 = prootLoader32()
        val loader32Path = if (loader32.exists() && loader32.length() > 0L) loader32.absolutePath else ""
        val ok = try {
            NativeTerminal.nativeCreateProot(
                id = id,
                rootfs = rootfsDir().absolutePath,
                shared = sharedDir().absolutePath,
                proot = proot.absolutePath,
                loader = loader.absolutePath,
                loader32 = loader32Path,
                internalTmp = internalTmpDir().absolutePath,
                prootTmp = prootTmpDir().absolutePath,
                cols = cols,
                rows = rows,
            )
        } catch (t: Throwable) {
            NativeTerminal.detachSink(id)
            return "[terminal] failed to start native engine: ${t.message}\n"
        }
        if (ok != 1) {
            val msg = runCatching { NativeTerminal.nativeLastError() }.getOrDefault("")
            NativeTerminal.detachSink(id)
            return "[terminal] proot failed to start${if (msg.isNotBlank()) ": $msg" else ""}\n"
        }
        return "ok"
    }

    fun write(id: String, data: String): Boolean =
        runCatching { NativeTerminal.nativeWrite(id, data) }.getOrDefault(false)

    fun resize(id: String, cols: Int, rows: Int): Boolean =
        runCatching { NativeTerminal.nativeResize(id, cols, rows) }.getOrDefault(false)

    fun kill(id: String): Boolean {
        NativeTerminal.detachSink(id)
        return runCatching { NativeTerminal.nativeKill(id) }.getOrDefault(false)
    }

    fun killAll() {
        runCatching { NativeTerminal.nativeKillAll() }
    }

    fun isInstalled(): Boolean {
        val root = rootfsDir()
        if (!File(root, ".installed").exists()) return false
        val busybox = File(root, "bin/busybox").toPath()
        val sh = File(root, "bin/sh").toPath()
        // /bin/sh в Alpine — абсолютный symlink на /bin/busybox (вне rootfs),
        // поэтому File.exists()/length() по нему ходить нельзя: проверяем
        // запись через NOFOLLOW_LINKS и читаем саму ссылку.
        if (!java.nio.file.Files.isRegularFile(
                busybox, java.nio.file.LinkOption.NOFOLLOW_LINKS
            ) || java.nio.file.Files.size(busybox) <= 0L
        ) return false
        if (java.nio.file.Files.isSymbolicLink(sh)) {
            val target = runCatching {
                java.nio.file.Files.readSymbolicLink(sh).toString()
            }.getOrDefault("")
            return target.contains("busybox")
        }
        return java.nio.file.Files.isRegularFile(
            sh, java.nio.file.LinkOption.NOFOLLOW_LINKS
        ) && java.nio.file.Files.size(sh) > 0L
    }

    fun markInstalled() {
        rootfsDir().mkdirs()
        File(rootfsDir(), ".installed").writeText("ok")
        // Старый rootfs лежал на внешнем FUSE-хранилище и был испорчен
        // (симлинки превращались в пустые файлы) — подчищаем в фоне.
        val legacy = File(appDataDir(), "rootfs")
        if (legacy.exists()) {
            Thread { runCatching { legacy.deleteRecursively() } }.start()
        }
    }

    fun clearRootfs() {
        killAll()
        val d = rootfsDir()
        runCatching { d.deleteRecursively() }
        d.mkdirs()
        // Подчищаем старое (битое) rootfs с внешнего FUSE-хранилища.
        runCatching { File(appDataDir(), "rootfs").deleteRecursively() }
    }

    fun startUnsandboxed(id: String, sink: EventChannel.EventSink): String {
        kill(id)
        NativeTerminal.attachSink(id, sink)

        val home = appExternalHome()
        val shell = if (File("/system/bin/sh").exists()) "/system/bin/sh" else "/bin/sh"
        val ok = try {
            NativeTerminal.nativeCreateShell(id, shell, home, 80, 24)
        } catch (t: Throwable) {
            NativeTerminal.detachSink(id)
            return "[terminal] system shell failed: ${t.message}\n"
        }
        if (ok != 1) {
            val msg = runCatching { NativeTerminal.nativeLastError() }.getOrDefault("")
            NativeTerminal.detachSink(id)
            return "[terminal] system shell failed${if (msg.isNotBlank()) ": $msg" else ""}\n"
        }
        return "ok"
    }

    fun appExternalHome(): String {
        val shared = sharedDir()
        if (shared.canRead()) return shared.absolutePath
        val ext = appContext.getExternalFilesDir(null)
        if (ext != null && ext.canRead()) return ext.absolutePath
        return appContext.filesDir.absolutePath
    }
}
