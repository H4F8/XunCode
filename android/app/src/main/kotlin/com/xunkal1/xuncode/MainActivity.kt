package com.xunkal1.xuncode

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val TERMINAL_CHANNEL = "com.xunkal1.xuncode/terminal"
    private val TERMINAL_EVENTS = "com.xunkal1.xuncode/terminal/events"
    private val STORAGE_CHANNEL = "com.xunkal1.xuncode/storage"
    private val UPDATE_CHANNEL = "com.xunkal1.xuncode/update"
    private val CORE_CHANNEL = "com.xunkal1.xuncode/core"

    private lateinit var terminalService: TerminalService
    private val sinks = mutableMapOf<String, EventChannel.EventSink>()
    private val coreExecutor = Executors.newSingleThreadExecutor()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        terminalService = TerminalService(applicationContext)
        NativeTerminal.init()

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TERMINAL_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "isAlpineInstalled" -> result.success(terminalService.isInstalled())
                "rootfsPath" -> result.success(terminalService.rootfsDir().absolutePath)
                "internalTmpDir" -> result.success(terminalService.internalTmpDir().absolutePath)
                "prootTmpDir" -> result.success(terminalService.prootTmpDir().absolutePath)
                "markAlpineInstalled" -> {
                    terminalService.markInstalled()
                    result.success(true)
                }
                "prootBinaryExists" -> {
                    val f = terminalService.prootBinary()
                    result.success(f.exists() && f.length() > 0)
                }
                "getNativeLibraryDir" -> {
                    result.success(applicationInfo.nativeLibraryDir)
                }
                "createUnsandboxed" -> {
                    val id = call.argument<String>("id") ?: return@setMethodCallHandler result.error("ARG", "missing id", null)
                    val sink = sinks[id]
                    if (sink == null) {
                        result.error("NO_SINK", "subscribe to events for id=$id first", null)
                    } else {
                        result.success(terminalService.startUnsandboxed(id, sink))
                    }
                }
                "create" -> {
                    val id = call.argument<String>("id") ?: return@setMethodCallHandler result.error("ARG", "missing id", null)
                    val cols = call.argument<Int>("cols") ?: 80
                    val rows = call.argument<Int>("rows") ?: 24
                    val sink = sinks[id]
                    if (sink == null) {
                        result.error("NO_SINK", "subscribe to events for id=$id first", null)
                    } else {
                        result.success(terminalService.create(id, cols, rows, sink))
                    }
                }
                "write" -> {
                    val id = call.argument<String>("id") ?: return@setMethodCallHandler result.error("ARG", "missing id", null)
                    val data = call.argument<String>("data") ?: ""
                    result.success(terminalService.write(id, data))
                }
                "resize" -> {
                    val id = call.argument<String>("id") ?: return@setMethodCallHandler result.error("ARG", "missing id", null)
                    val cols = call.argument<Int>("cols") ?: 80
                    val rows = call.argument<Int>("rows") ?: 24
                    result.success(terminalService.resize(id, cols, rows))
                }
                "kill" -> {
                    val id = call.argument<String>("id") ?: return@setMethodCallHandler result.error("ARG", "missing id", null)
                    result.success(terminalService.kill(id))
                }
                "killAll" -> {
                    terminalService.killAll()
                    result.success(true)
                }
                "clearRootfs" -> {
                    runCatching { terminalService.clearRootfs() }
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CORE_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method != "invoke") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val method = call.argument<String>("method")
            val argsJson = call.argument<String>("args") ?: "{}"
            if (method == null) {
                result.error("ARG", "missing method", null)
                return@setMethodCallHandler
            }
            // Rust-операции (обход workspace, распаковка архивов) блокирующие,
            // поэтому выполняем их вне главного потока, а результат отдаём в UI-поток.
            coreExecutor.execute {
                val reply = try {
                    NativeCore.nativeInvoke(method, argsJson)
                } catch (t: Throwable) {
                    JSONObject()
                        .put("ok", false)
                        .put("error", t.message ?: "native core error")
                        .toString()
                }
                runOnUiThread { result.success(reply) }
            }
        }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, TERMINAL_EVENTS).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                    val id = (arguments as? Map<*, *>)?.get("id") as? String
                        ?: (arguments as? String)
                        ?: return events.error("ARG", "missing id", null)
                    sinks[id] = events
                    NativeTerminal.attachSink(id, events)
                }
                override fun onCancel(arguments: Any?) {
                    val id = (arguments as? Map<*, *>)?.get("id") as? String
                        ?: (arguments as? String)
                        ?: return
                    sinks.remove(id)
                    NativeTerminal.detachSink(id)
                    terminalService.kill(id)
                }
            }
        )

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATE_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "getInstallSource" -> {
                    val installer = runCatching {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            packageManager.getInstallSourceInfo(packageName).installingPackageName
                        } else {
                            @Suppress("DEPRECATION")
                            packageManager.getInstallerPackageName(packageName)
                        }
                    }.getOrNull()
                    result.success(installer)
                }
                "getAppVersion" -> {
                    val version = runCatching {
                        packageManager.getPackageInfo(packageName, 0).versionName
                    }.getOrNull()
                    if (version != null) result.success(version) else result.error("NO_VERSION", "versionName is null", null)
                }
                "openRustoreAppPage" -> {
                    val uri = Uri.parse("https://www.rustore.ru/catalog/app/$packageName")
                    val inStore = Intent(Intent.ACTION_VIEW, uri).apply {
                        setPackage("ru.vk.store")
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    val fallback = Intent(Intent.ACTION_VIEW, uri).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    var ok = runCatching { startActivity(inStore); true }.getOrDefault(false)
                    if (!ok) ok = runCatching { startActivity(fallback); true }.getOrDefault(false)
                    result.success(ok)
                }
                "canRequestPackageInstalls" -> {
                    val ok = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        packageManager.canRequestPackageInstalls()
                    } else true
                    result.success(ok)
                }
                "requestPackageInstallPermission" -> {
                    val ok = runCatching {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            val intent = Intent(
                                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:$packageName")
                            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                            true
                        } else false
                    }.getOrDefault(false)
                    result.success(ok)
                }
                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.error("ARG", "missing path", null)
                    } else {
                        result.success(installApk(path))
                    }
                }
                "openPath" -> {
                    // Открыть папку в системном файловом менеджере.
                    // file:// через url_launcher на Android 8+ не работает
                    // (FileUriExposedException), нужен SAF document URI.
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.error("ARG", "missing path", null)
                    } else {
                        result.success(runCatching {
                            val dir = File(path)
                            if (!dir.exists()) dir.mkdirs()
                            val rel = dir.absolutePath
                                .removePrefix("/storage/emulated/0/")
                                .removePrefix("/")
                            val docUri = android.provider.DocumentsContract.buildDocumentUri(
                                "com.android.externalstorage.documents", "primary:$rel")
                            val intent = Intent(Intent.ACTION_VIEW)
                                .setDataAndType(docUri, "vnd.android.document/directory")
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                            true
                        }.getOrDefault(false))
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STORAGE_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "appDataDir" -> result.success(terminalService.appDataDir().absolutePath)
                "sharedDir" -> result.success(terminalService.sharedDir().absolutePath)
                "hasAllFilesAccess" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        result.success(Environment.isExternalStorageManager())
                    } else {
                        result.success(true)
                    }
                }
                "requestAllFilesAccess" -> {
                    runCatching {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            val intent = Intent(
                                Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                                Uri.parse("package:" + packageName),
                            )
                            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                        }
                    }
                    result.success(true)
                }
                "ensureLayout" -> {
                    runCatching {
                        val app = terminalService.appDataDir()
                        listOf("plugins", "cache", "proot", "prefs", "database", "logs", "tmp")
                            .forEach { File(app, it).mkdirs() }
                        // Alpine rootfs и временные каталоги PRoot живут во
                        // внутреннем app-private хранилище (filesDir), где
                        // поддерживаются симлинки (внешний FUSE их ломает).
                        terminalService.internalTmpDir()
                        terminalService.prootTmpDir()
                        terminalService.rootfsDir()
                        // Подчищаем старый битый rootfs с внешнего хранилища.
                        val legacy = File(app, "rootfs")
                        if (legacy.exists()) {
                            Thread { runCatching { legacy.deleteRecursively() } }.start()
                        }
                        val shared = terminalService.sharedDir()
                        listOf("Projects", "Downloads", "Backups", "Exports", "Languages")
                            .forEach { File(shared, it).mkdirs() }
                    }
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    /** Запускает системный установщик APK через FileProvider. */
    private fun installApk(path: String): String {
        return try {
            val file = File(path)
            if (!file.exists() || file.length() == 0L) return "error: file not found"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                !packageManager.canRequestPackageInstalls()
            ) {
                val intent = Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:$packageName")
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                startActivity(intent)
                return "permission"
            }
            val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            "ok"
        } catch (t: Throwable) {
            "error: ${t.message}"
        }
    }

    override fun onDestroy() {
        runCatching { coreExecutor.shutdownNow() }
        runCatching { terminalService.killAll() }
        super.onDestroy()
    }
}
