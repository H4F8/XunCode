package com.xunkal1.xuncode

import android.content.Context
import android.os.Environment
import io.flutter.plugin.common.EventChannel
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.io.OutputStream
import java.util.concurrent.ConcurrentHashMap

/**
 * TerminalService — управляет proot+Alpine сессиями через AXS.
 *
 * AXS (Acode eXecution Server) запускает PTY-сессии, а PRoot предоставляет
 * Alpine rootfs поверх Android без root-прав.
 *
 * Бинарники proot встроены в APK через jniLibs/arm64-v8a/ и доступны
 * в nativeLibraryDir с правами на исполнение (Android сам выдаёт права .so из APK):
 * libproot.so — сам PRoot, libloader.so / libloader32.so — его загрузчики.
 *
 * Rootfs и временные каталоги PRoot обязаны лежать во внутреннем
 * app-private хранилище (filesDir): внешний FUSE (/storage/emulated/...)
 * не поддерживает симлинки, из-за чего /bin/sh и /bin/busybox превращались
 * в нулевые файлы и Alpine не запускался.
 */
class TerminalService(private val appContext: Context) {

    private val sessions = ConcurrentHashMap<String, TerminalSession>()
    internal val outputHandler = android.os.Handler(android.os.Looper.getMainLooper())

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
        val session = TerminalSession(this, id, cols, rows, sink)
        sessions[id] = session
        return session.start()
    }

    fun write(id: String, data: String): Boolean {
        val s = sessions[id] ?: return false
        return s.write(data)
    }

    fun resize(id: String, cols: Int, rows: Int): Boolean {
        val s = sessions[id] ?: return false
        s.resize(cols, rows)
        return true
    }

    fun kill(id: String): Boolean {
        val s = sessions.remove(id) ?: return false
        s.kill()
        return true
    }

    fun killAll() {
        sessions.values.forEach { runCatching { it.kill() } }
        sessions.clear()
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
        val session = TerminalSession(this, id, 80, 24, sink, useSystemSh = true)
        sessions[id] = session
        return session.start()
    }

    fun appExternalHome(): String {
        val shared = sharedDir()
        if (shared.canRead()) return shared.absolutePath
        val ext = appContext.getExternalFilesDir(null)
        if (ext != null && ext.canRead()) return ext.absolutePath
        return appContext.filesDir.absolutePath
    }
}

class TerminalSession(
    private val service: TerminalService,
    val id: String,
    @Volatile var cols: Int,
    @Volatile var rows: Int,
    private val sink: EventChannel.EventSink,
    private val useSystemSh: Boolean = false,
) {
    private var process: Process? = null
    private var writer: OutputStream? = null
    private var readerThread: Thread? = null
    private var isClosing = false

    fun start(): String {
        if (useSystemSh) return startSystemSh()

        val proot = service.prootBinary()
        val loader = service.prootLoader()
        val loader32 = service.prootLoader32()
        val rootfs = service.rootfsDir()

        if (!proot.exists() || proot.length() == 0L) {
            return emit("[terminal] proot binary missing from APK")
        }
        if (!loader.exists() || loader.length() == 0L) {
            return emit("[terminal] proot loader missing from APK")
        }
        if (!service.isInstalled()) {
            return emit("[terminal] Alpine rootfs not installed yet")
        }

        return try {
            val shared = service.sharedDir().absolutePath
            val tmpDir = service.prootTmpDir()
            val internalTmp = service.internalTmpDir()

            // Новый PRoot (v5.1.x): реальный бинарник — libproot.so,
            // загрузчики — libloader.so / libloader32.so; без seccomp
            // (PROOT_NO_SECCOMP=1) на Android 13+ tracee не падает по SIGSEGV.
            // /usr/bin/env внутри rootfs выставляет корректные HOME/TMPDIR/PATH
            // для гостя, не протекая host-путями Android.
            val args = mutableListOf(
                proot.absolutePath,
                "-0",
                "--link2symlink",
                "-r", rootfs.absolutePath,
                "-w", "/home/user",
                "-b", "/dev",
                "-b", "/proc",
                "-b", "/sys",
                "-b", "/dev/urandom:/dev/random",
                "-b", "/proc/self/fd:/dev/fd",
                "-b", "$shared:/sdcard/XunCode",
                "-b", "$shared:/home/user",
                "/usr/bin/env",
                "HOME=/home/user",
                "TMPDIR=/tmp",
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                "/bin/sh", "-l",
            )
            val pb = ProcessBuilder(args)
            pb.environment().apply {
                put("HOME", internalTmp.absolutePath)
                put("TERM", "xterm-256color")
                put("PS1", "alpine:\\w# ")
                put("LANG", "C.UTF-8")
                put("PROOT_NO_SECCOMP", "1")
                put("PROOT_LOADER", loader.absolutePath)
                if (loader32.exists() && loader32.length() > 0L) {
                    put("PROOT_LOADER_32", loader32.absolutePath)
                }
                put("PROOT_TMP_DIR", tmpDir.absolutePath)
                put("TMPDIR", tmpDir.absolutePath)
                put("XUNCODE_HOME", "/sdcard/XunCode")
            }
            pb.redirectErrorStream(true)

            val p = pb.start()
            process = p
            writer = p.outputStream

            // На старых Android proot может молча упасть — проверяем,
            // что процесс жив хотя бы 300 мс, иначе fallback.
            Thread.sleep(300)
            if (!p.isAlive) {
                val exit = try { p.exitValue() } catch (_: Throwable) { -1 }
                val dying = runCatching {
                    val sb = StringBuilder()
                    val buf = CharArray(1024)
                    val r = InputStreamReader(p.inputStream, Charsets.UTF_8)
                    while (r.ready()) {
                        val n = r.read(buf)
                        if (n <= 0) break
                        sb.append(buf, 0, n)
                    }
                    sb.toString().trim().replace("\n", " | ").take(400)
                }.getOrDefault("")
                emit(if (dying.isNotBlank()) {
                    "[terminal] proot exited early (code $exit): $dying\n"
                } else {
                    "[terminal] proot exited early (code $exit), using limited shell\n"
                })
                return startSystemSh()
            }

            readerThread = Thread({ pumpOutput(p) }, "term-$id-reader").apply { isDaemon = true; start() }
            "ok"
        } catch (t: Throwable) {
            emit("[terminal] failed to start: ${t.message}\n")
        }
    }

    private fun startSystemSh(): String {
        return try {
            val home = service.appExternalHome()
            val shellPath = if (java.io.File("/system/bin/sh").exists()) "/system/bin/sh" else "/bin/sh"
            val pb = ProcessBuilder(shellPath)
            pb.directory(java.io.File(home))
            pb.environment().apply {
                put("HOME", home)
                put("PWD", home)
                put("TERM", "xterm-256color")
                put("PS1", "$ ")
                put("COLUMNS", cols.toString())
                put("LINES", rows.toString())
                put("PATH", "/sbin:/system/sbin:/system/bin:/system/xbin:/vendor/bin:/vendor/xbin")
            }
            pb.redirectErrorStream(true)
            val p = pb.start()
            process = p
            writer = p.outputStream
            readerThread = Thread({ pumpOutput(p) }, "term-$id-reader").apply { isDaemon = true; start() }
            emit(buildString {
                append("[terminal] limited Android shell — proot not available\n")
                append("Working directory: $home\n")
                append("Available: ls, cat, ps, busybox subset.\n\n")
            })
            "ok"
        } catch (t: Throwable) {
            emit("[terminal] system sh failed: ${t.message}\n")
        }
    }

    private fun pumpOutput(p: Process) {
        val reader = BufferedReader(InputStreamReader(p.inputStream, Charsets.UTF_8))
        val batch = StringBuilder(8192)
        val buf = CharArray(4096)
        try {
            while (!Thread.currentThread().isInterrupted) {
                val n = reader.read(buf)
                if (n <= 0) break
                batch.append(buf, 0, n)
                if (batch.endsWith("\n") || batch.length >= 4096) {
                    flushBatch(batch)
                }
            }
        } catch (_: Throwable) {}
        finally {
            flushBatch(batch)
            if (!isClosing) {
                service.outputHandler.post { runCatching { sink.endOfStream() } }
            }
        }
    }

    private fun flushBatch(batch: StringBuilder) {
        if (batch.isEmpty()) return
        val text = batch.toString()
        batch.setLength(0)
        service.outputHandler.post { runCatching { sink.success(text) } }
    }

    fun write(data: String): Boolean {
        val w = writer ?: return false
        return try { w.write(data.toByteArray(Charsets.UTF_8)); w.flush(); true }
        catch (_: Throwable) { false }
    }

    fun resize(c: Int, r: Int) { cols = c; rows = r }

    fun kill() {
        if (isClosing) return
        isClosing = true
        runCatching { writer?.close() }
        runCatching { process?.destroy() }
        runCatching { readerThread?.interrupt() }
        process = null; writer = null; readerThread = null
    }

    private fun emit(msg: String): String {
        postToMain { runCatching { sink.success(msg) } }
        return msg
    }

    private fun postToMain(block: () -> Unit) {
        android.os.Handler(service.appContextLooper()).post(block)
    }
}

private fun TerminalService.appContextLooper() = android.os.Looper.getMainLooper()
