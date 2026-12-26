package com.polyhrom.poly_music

import android.appwidget.AppWidgetManager
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.media.MediaScannerConnection
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.Settings
import android.view.WindowManager
import androidx.core.content.FileProvider
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.lang.ref.WeakReference
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import kotlin.math.min

// audio_service needs its activity so the background engine and the UI share one Flutter engine.
class MainActivity : AudioServiceActivity() {
    private val musicIoExecutor = Executors.newSingleThreadExecutor()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        PolyAodHost.attachActivity(this)
        handleIncomingAodIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingAodIntent(intent)
    }

    private fun handleIncomingAodIntent(intent: Intent?) {
        if (intent == null) return
        val nonce = intent.getStringExtra(EXTRA_INTERNAL_NONCE)
        intent.removeExtra(EXTRA_INTERNAL_NONCE)
        val trusted = nonce != null && nonce == internalIntentNonce
        if (!trusted) {
            intent.removeExtra(EXTRA_LAUNCH_AOD)
            intent.removeExtra(EXTRA_WIDGET_CMD)
            // External deep links or notification intents must never keep MainActivity
            // showing over the lockscreen.
            PolyAodHost.setInAodMode(applicationContext, false)
            clearAodWindowFlags()
            return
        }
        val launchAod = intent.getBooleanExtra(EXTRA_LAUNCH_AOD, false)
        if (launchAod) {
            intent.removeExtra(EXTRA_LAUNCH_AOD)
            val snap = PolyAodRenderer.loadSnapshot(this)
            PolyAodHost.setInAodMode(applicationContext, true)
            applyAodWindowFlags(snap.brightness)
            PolyAodHost.notifyDartScreenOffTrigger()
        } else {
            PolyAodHost.setInAodMode(applicationContext, false)
            clearAodWindowFlags()
        }
        val widgetCmd = intent.getStringExtra(EXTRA_WIDGET_CMD)
        if (!widgetCmd.isNullOrBlank()) {
            intent.removeExtra(EXTRA_WIDGET_CMD)
            PolyAodHost.deliverOrQueueWidgetCmd(widgetCmd)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        PolyAodHost.bindEngine(applicationContext, this, flutterEngine)
        PolyPowerNetHost.bindEngine(applicationContext, flutterEngine)

        // Live progress/status stream for background Android OTA downloads.
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "poly/install_events").setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    OtaDownloadBus.attachSink(events)
                }

                override fun onCancel(arguments: Any?) {
                    OtaDownloadBus.attachSink(null)
                }
            },
        )

        // In-app updates: Dart or OtaDownloadService downloads & verifies the APK
        // into files/ota_update/, this hands it to the system installer.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "poly/install").setMethodCallHandler { call, result ->
            when (call.method) {
                "startBackgroundDownload" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    val sha256 = call.argument<String>("sha256")?.trim().orEmpty()
                    val versionName = call.argument<String>("versionName")?.trim().orEmpty()
                    val fileName = call.argument<String>("fileName")?.trim().orEmpty().ifEmpty { "poly-update.apk" }
                    val authHeader = call.argument<String>("authHeader")
                    if (url.isEmpty() || sha256.length != 64) {
                        result.error("bad_args", "missing url or sha256", null)
                    } else {
                        OtaDownloadService.start(
                            context = applicationContext,
                            url = url,
                            sha256 = sha256,
                            versionName = versionName,
                            fileName = fileName,
                            authHeader = authHeader,
                        )
                        result.success(true)
                    }
                }
                "cancelBackgroundDownload" -> {
                    OtaDownloadService.cancel(applicationContext)
                    result.success(null)
                }
                "clearOtaStage" -> {
                    OtaDownloadService.clearStagedAndNotifications(applicationContext)
                    result.success(true)
                }
                "getBackgroundDownloadState" -> {
                    result.success(OtaDownloadBus.currentSnapshot())
                }
                "canInstall" -> result.success(
                    Build.VERSION.SDK_INT < Build.VERSION_CODES.O || packageManager.canRequestPackageInstalls()
                )
                "askPermission" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startActivity(
                            Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName"))
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        )
                    }
                    result.success(null)
                }
                // The installed APK: the base an update patch is applied to.
                "apkPath" -> result.success(applicationInfo.sourceDir)
                // Launcher icon: enable the chosen alias, disable the others (the app keeps running).
                "setIcon" -> {
                    val want = call.argument<String>("name")
                    val all = call.argument<List<String>>("all") ?: emptyList()
                    if (want == null || want !in all) {
                        result.error("bad_icon", "unknown icon", null)
                    } else {
                        val pm = packageManager
                        for (n in all) {
                            pm.setComponentEnabledSetting(
                                ComponentName(this, "$packageName.$n"),
                                if (n == want) PackageManager.COMPONENT_ENABLED_STATE_ENABLED else PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
                                PackageManager.DONT_KILL_APP,
                            )
                        }
                        result.success(null)
                    }
                }
                "install" -> {
                    val path = call.argument<String>("path")
                    val file = path?.let { File(it) }
                    val dir = File(filesDir, "ota_update").canonicalFile
                    // Only our own update folder, nothing else on the device.
                    if (file == null || !file.isFile || file.canonicalFile.parentFile != dir) {
                        result.error("bad_path", "not an update file", null)
                    } else if (!verifyUpdateApkMatchesSelf(this, file)) {
                        try {
                            file.delete()
                        } catch (_: Throwable) {
                        }
                        result.error("bad_signature", "APK signing certificate mismatch", null)
                    } else {
                        val uri = FileProvider.getUriForFile(this, "$packageName.ota_update_provider", file)
                        startActivity(
                            Intent(Intent.ACTION_VIEW)
                                .setDataAndType(uri, "application/vnd.android.package-archive")
                                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                        )
                        result.success(null)
                    }
                }
                "isUnmeteredWifi" -> {
                    val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                    val ok = if (cm == null) {
                        false
                    } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        val net = cm.activeNetwork
                        val caps = net?.let { cm.getNetworkCapabilities(it) }
                        caps != null && (
                            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ||
                                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
                            )
                    } else {
                        @Suppress("DEPRECATION")
                        val info = cm.activeNetworkInfo
                        @Suppress("DEPRECATION")
                        info != null && info.isConnected && info.type == ConnectivityManager.TYPE_WIFI
                    }
                    result.success(ok)
                }
                "getSystemProxy" -> {
                    var host: String? = null
                    var port = -1
                    var exclusions: List<String> = emptyList()
                    try {
                        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                        val proxyInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            cm?.defaultProxy
                        } else {
                            null
                        }
                        if (proxyInfo != null && !proxyInfo.host.isNullOrBlank() && proxyInfo.port > 0) {
                            host = proxyInfo.host
                            port = proxyInfo.port
                            exclusions = proxyInfo.exclusionList?.toList() ?: emptyList()
                        } else {
                            val propHost = System.getProperty("https.proxyHost")?.trim()
                                ?.takeIf { it.isNotEmpty() }
                                ?: System.getProperty("http.proxyHost")?.trim()
                                    ?.takeIf { it.isNotEmpty() }
                            val propPort = (System.getProperty("https.proxyPort")
                                ?: System.getProperty("http.proxyPort"))?.trim()?.toIntOrNull() ?: -1
                            if (!propHost.isNullOrBlank() && propPort > 0) {
                                host = propHost
                                port = propPort
                                val nonProxy = System.getProperty("http.nonProxyHosts").orEmpty()
                                exclusions = nonProxy.split('|').map { it.trim() }.filter { it.isNotEmpty() }
                            }
                        }
                    } catch (_: Throwable) {
                    }
                    if (!host.isNullOrBlank() && port > 0) {
                        result.success(
                            mapOf(
                                "host" to host,
                                "port" to port,
                                "exclusions" to exclusions,
                            ),
                        )
                    } else {
                        result.success(null)
                    }
                }
                "saveToMusicFolder" -> {
                    val srcPath = call.argument<String>("sourcePath")
                    val fileName = call.argument<String>("fileName")
                    val mimeType = call.argument<String>("mimeType") ?: "audio/mp4"
                    val skipIfExists = call.argument<Boolean>("skipIfExists") ?: false
                    val srcFile = srcPath?.let { File(it) }
                    if (srcFile == null || !srcFile.isFile || fileName.isNullOrBlank() || musicIoExecutor.isShutdown) {
                        result.success(false)
                    } else {
                        try {
                            musicIoExecutor.execute {
                                var ok = false
                                try {
                                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                        val relPath = "${Environment.DIRECTORY_MUSIC}/Poly Music/"
                                        val resolver = contentResolver
                                        var alreadyPresent = false
                                        if (skipIfExists) {
                                            resolver.query(
                                                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                                                arrayOf(MediaStore.Audio.Media._ID),
                                                "${MediaStore.Audio.Media.DISPLAY_NAME} = ? AND ${MediaStore.Audio.Media.RELATIVE_PATH} = ? AND ${MediaStore.Audio.Media.SIZE} > 0",
                                                arrayOf(fileName, relPath),
                                                null,
                                            )?.use { cursor ->
                                                alreadyPresent = cursor.moveToFirst()
                                            }
                                        }
                                        if (alreadyPresent) {
                                            ok = true
                                        } else {
                                            resolver.delete(
                                                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                                                "${MediaStore.Audio.Media.DISPLAY_NAME} = ? AND ${MediaStore.Audio.Media.RELATIVE_PATH} = ?",
                                                arrayOf(fileName, relPath),
                                            )
                                            val values = ContentValues().apply {
                                                put(MediaStore.Audio.Media.DISPLAY_NAME, fileName)
                                                put(MediaStore.Audio.Media.MIME_TYPE, mimeType)
                                                put(MediaStore.Audio.Media.RELATIVE_PATH, relPath)
                                                put(MediaStore.Audio.Media.IS_PENDING, 1)
                                            }
                                            val uri = resolver.insert(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, values)
                                            if (uri != null) {
                                                var wrote = false
                                                try {
                                                    val out = resolver.openOutputStream(uri)
                                                    if (out != null) {
                                                        out.use { stream ->
                                                            srcFile.inputStream().use { inp -> inp.copyTo(stream) }
                                                        }
                                                        values.clear()
                                                        values.put(MediaStore.Audio.Media.IS_PENDING, 0)
                                                        resolver.update(uri, values, null, null)
                                                        wrote = true
                                                    }
                                                } catch (_: Throwable) {
                                                    wrote = false
                                                }
                                                if (!wrote) {
                                                    try {
                                                        resolver.delete(uri, null, null)
                                                    } catch (_: Throwable) {
                                                    }
                                                }
                                                ok = wrote
                                            }
                                        }
                                    } else {
                                        @Suppress("DEPRECATION")
                                        val dir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC), "Poly Music")
                                        dir.mkdirs()
                                        val canonicalDir = dir.canonicalFile
                                        val dst = File(dir, fileName)
                                        if (dst.canonicalFile.parentFile != canonicalDir) {
                                            ok = false
                                        } else if (skipIfExists && dst.isFile && dst.length() > 0L) {
                                            ok = true
                                        } else {
                                            srcFile.copyTo(dst, overwrite = true)
                                            MediaScannerConnection.scanFile(this, arrayOf(dst.absolutePath), arrayOf(mimeType), null)
                                            ok = true
                                        }
                                    }
                                } catch (_: Throwable) {
                                    ok = false
                                }
                                runOnUiThread { result.success(ok) }
                            }
                        } catch (_: RejectedExecutionException) {
                            result.success(false)
                        }
                    }
                }
                "openMusicFolder" -> {
                    val hasPolyDir = try {
                        @Suppress("DEPRECATION")
                        val pubDir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC), "Poly Music")
                        if (pubDir.isDirectory) {
                            true
                        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            val relPath = "${Environment.DIRECTORY_MUSIC}/Poly Music/"
                            var found = false
                            contentResolver.query(
                                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                                arrayOf(MediaStore.Audio.Media._ID),
                                "${MediaStore.Audio.Media.RELATIVE_PATH} = ?",
                                arrayOf(relPath),
                                null,
                            )?.use { c -> found = c.moveToFirst() }
                            found
                        } else {
                            false
                        }
                    } catch (_: Throwable) {
                        true
                    }
                    val polyDocUri = DocumentsContract.buildDocumentUri(
                        "com.android.externalstorage.documents",
                        "primary:Music/Poly Music",
                    )
                    val musicDocUri = DocumentsContract.buildDocumentUri(
                        "com.android.externalstorage.documents",
                        "primary:Music",
                    )
                    val primaryTarget = if (hasPolyDir) polyDocUri else musicDocUri
                    fun tryOpen(intent: Intent): Boolean {
                        return try {
                            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            startActivity(intent)
                            true
                        } catch (_: Throwable) {
                            false
                        }
                    }
                    var opened = tryOpen(
                        Intent(Intent.ACTION_VIEW).setDataAndType(primaryTarget, DocumentsContract.Document.MIME_TYPE_DIR),
                    )
                    if (!opened) {
                        opened = tryOpen(
                            Intent(Intent.ACTION_VIEW).setDataAndType(primaryTarget, "resource/folder"),
                        )
                    }
                    if (!opened) {
                        opened = tryOpen(Intent(Intent.ACTION_VIEW, primaryTarget))
                    }
                    if (!opened && primaryTarget != musicDocUri) {
                        opened = tryOpen(
                            Intent(Intent.ACTION_VIEW).setDataAndType(musicDocUri, DocumentsContract.Document.MIME_TYPE_DIR),
                        )
                    }
                    if (!opened) {
                        val fileApps = listOf(
                            "com.google.android.documentsui",
                            "com.android.documentsui",
                            "com.sec.android.app.myfiles",
                            "com.mi.android.globalFileexplorer",
                            "com.android.fileexplorer",
                        )
                        for (pkg in fileApps) {
                            val launch = packageManager.getLaunchIntentForPackage(pkg)
                            if (launch != null && tryOpen(launch)) {
                                opened = true
                                break
                            }
                        }
                    }
                    result.success(opened)
                }
                "removeFromMusicFolder" -> {
                    val names = call.argument<List<String>>("fileNames") ?: emptyList()
                    if (musicIoExecutor.isShutdown) {
                        result.success(null)
                    } else {
                        try {
                            musicIoExecutor.execute {
                                try {
                                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                        val relPath = "${Environment.DIRECTORY_MUSIC}/Poly Music/"
                                        for (n in names) {
                                            contentResolver.delete(
                                                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                                                "${MediaStore.Audio.Media.DISPLAY_NAME} = ? AND ${MediaStore.Audio.Media.RELATIVE_PATH} = ?",
                                                arrayOf(n, relPath),
                                            )
                                        }
                                    } else {
                                        @Suppress("DEPRECATION")
                                        val dir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC), "Poly Music")
                                        val canonicalDir = dir.canonicalFile
                                        for (n in names) {
                                            val dst = File(dir, n)
                                            if (dst.canonicalFile.parentFile == canonicalDir) {
                                                dst.delete()
                                            }
                                        }
                                    }
                                } catch (_: Throwable) {}
                                runOnUiThread { result.success(null) }
                            }
                        } catch (_: RejectedExecutionException) {
                            result.success(null)
                        }
                    }
                }
                "clearMusicFolder" -> {
                    if (musicIoExecutor.isShutdown) {
                        result.success(null)
                    } else {
                        try {
                            musicIoExecutor.execute {
                                try {
                                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                        val relPath = "${Environment.DIRECTORY_MUSIC}/Poly Music/"
                                        contentResolver.delete(
                                            MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                                            "${MediaStore.Audio.Media.RELATIVE_PATH} = ?",
                                            arrayOf(relPath),
                                        )
                                    } else {
                                        @Suppress("DEPRECATION")
                                        val dir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC), "Poly Music")
                                        dir.listFiles()?.forEach { if (it.isFile) it.delete() }
                                    }
                                } catch (_: Throwable) {}
                                runOnUiThread { result.success(null) }
                            }
                        } catch (_: RejectedExecutionException) {
                            result.success(null)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    @Suppress("DEPRECATION")
    internal fun applyAodWindowFlags(brightness: Float) {
        runOnUiThread {
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                    setShowWhenLocked(true)
                    setTurnScreenOn(true)
                } else {
                    window.addFlags(
                        WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                            WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON,
                    )
                }
                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                val ctrl = WindowCompat.getInsetsController(window, window.decorView)
                ctrl.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                ctrl.hide(WindowInsetsCompat.Type.systemBars())
                val lp = window.attributes
                lp.screenBrightness = brightness.coerceIn(0.01f, 1.0f)
                window.attributes = lp
            } catch (_: Throwable) {
            }
        }
    }

    internal fun setWindowBrightnessOnly(brightness: Float) {
        runOnUiThread {
            try {
                val lp = window.attributes
                lp.screenBrightness = brightness.coerceIn(0.01f, 1.0f)
                window.attributes = lp
            } catch (_: Throwable) {
            }
        }
    }

    @Suppress("DEPRECATION")
    internal fun clearAodWindowFlags() {
        runOnUiThread {
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                    setShowWhenLocked(false)
                    setTurnScreenOn(false)
                }
                window.clearFlags(
                    WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON or
                        WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                        WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON,
                )
                val ctrl = WindowCompat.getInsetsController(window, window.decorView)
                ctrl.show(WindowInsetsCompat.Type.systemBars())
                val lp = window.attributes
                lp.screenBrightness = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                window.attributes = lp
            } catch (_: Throwable) {
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        // Keep PolyPowerNetHost bound to the shared AudioService FlutterEngine across
        // Activity destruction/recreation; PolyPowerNetHost tears down in
        // EngineLifecycleListener.onEngineWillDestroy() when the engine actually dies.
        PolyAodHost.detachEngine(flutterEngine)
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        musicIoExecutor.shutdown()
        clearAodWindowFlags()
        PolyPowerNetHost.onActivityDestroy()
        PolyAodHost.detachActivity(this)
        super.onDestroy()
    }

    companion object {
        const val EXTRA_LAUNCH_AOD = "poly_launch_aod"
        const val EXTRA_WIDGET_CMD = "poly_widget_cmd"
        internal const val EXTRA_INTERNAL_NONCE = "poly_internal_nonce"
        internal val internalIntentNonce: String = run {
            val bytes = ByteArray(16)
            java.security.SecureRandom().nextBytes(bytes)
            bytes.joinToString("") { "%02x".format(it) }
        }
    }
}

internal object PolyAodHost {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private val stateLock = Any()

    @Volatile
    private var appContext: Context? = null

    @Volatile
    private var currentActivity: MainActivity? = null

    @Volatile
    private var boundEngine: FlutterEngine? = null

    @Volatile
    private var channel: MethodChannel? = null

    @Volatile
    private var dartAodReady: Boolean = false

    private var readyEngineRef: WeakReference<FlutterEngine>? = null
    private var lifecycleListeningEngineRef: WeakReference<FlutterEngine>? = null

    private var pendingWidgetCmd: String? = null
    private var pendingAutoAod: Boolean = false

    private var proximitySensorManager: SensorManager? = null
    private var proximityListener: SensorEventListener? = null

    @Volatile
    private var inAodMode: Boolean = false

    @Volatile
    private var lastAutoWakeMs: Long = 0L

    @Volatile
    private var autoScreenOffEnabled: Boolean = false

    @Volatile
    private var autoChargingOnly: Boolean = false

    @Volatile
    private var isMusicPlaying: Boolean = false

    @Volatile
    private var receiverRegistered: Boolean = false

    @Suppress("DEPRECATION")
    private fun acquireBriefWakeLock(context: Context) {
        try {
            val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return
            val wl = pm.newWakeLock(
                PowerManager.SCREEN_DIM_WAKE_LOCK or
                    PowerManager.ACQUIRE_CAUSES_WAKEUP or
                    PowerManager.ON_AFTER_RELEASE,
                "poly_music:aod_wake",
            )
            wl.setReferenceCounted(false)
            wl.acquire(2800L)
        } catch (_: Throwable) {
        }
    }

    private val screenOffReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent?) {
            if (intent?.action != Intent.ACTION_SCREEN_OFF) return
            val nowMs = SystemClock.elapsedRealtime()
            if (inAodMode && (nowMs - lastAutoWakeMs) < 2500L) return
            if (inAodMode) {
                val appCtx = appContext ?: context.applicationContext ?: context
                inAodMode = false
                syncScreenOffReceiver(appCtx)
                currentActivity?.clearAodWindowFlags()
                notifyDartExitAod()
                return
            }
            if (!autoScreenOffEnabled || !isMusicPlaying) return
            if (autoChargingOnly && !isDeviceCharging(context)) return

            lastAutoWakeMs = nowMs
            inAodMode = true
            acquireBriefWakeLock(context)

            val act = currentActivity
            val canBackgroundWake = Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
                Settings.canDrawOverlays(context)

            if (act != null) {
                val snap = PolyAodRenderer.loadSnapshot(context)
                act.applyAodWindowFlags(snap.brightness)
                try {
                    context.startActivity(
                        Intent(context, MainActivity::class.java)
                            .putExtra(MainActivity.EXTRA_LAUNCH_AOD, true)
                            .putExtra(MainActivity.EXTRA_INTERNAL_NONCE, MainActivity.internalIntentNonce)
                            .addFlags(
                                Intent.FLAG_ACTIVITY_NEW_TASK or
                                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                                    Intent.FLAG_ACTIVITY_NO_ANIMATION,
                            ),
                    )
                } catch (_: Throwable) {
                }
                notifyDartScreenOffTrigger()
            } else if (canBackgroundWake) {
                synchronized(stateLock) {
                    pendingAutoAod = true
                }
                try {
                    context.startActivity(
                        Intent(context, MainActivity::class.java)
                            .putExtra(MainActivity.EXTRA_LAUNCH_AOD, true)
                            .putExtra(MainActivity.EXTRA_INTERNAL_NONCE, MainActivity.internalIntentNonce)
                            .addFlags(
                                Intent.FLAG_ACTIVITY_NEW_TASK or
                                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                                    Intent.FLAG_ACTIVITY_NO_ANIMATION,
                            ),
                    )
                } catch (_: Throwable) {
                }
            } else {
                inAodMode = false
            }
        }
    }

    fun hasActiveActivity(): Boolean = currentActivity != null

    fun setInAodMode(ctx: Context, active: Boolean) {
        inAodMode = active
        if (!active) {
            synchronized(stateLock) {
                pendingAutoAod = false
            }
        }
        syncScreenOffReceiver(appContext ?: ctx.applicationContext ?: ctx)
    }

    fun notifyDartExitAod() {
        val ch = synchronized(stateLock) {
            pendingAutoAod = false
            if (dartAodReady) channel else null
        } ?: return
        mainHandler.post {
            try {
                ch.invokeMethod("onExitAodTrigger", null)
            } catch (_: Throwable) {
            }
        }
    }

    fun attachActivity(activity: MainActivity) {
        appContext = activity.applicationContext
        currentActivity = activity
    }

    fun detachActivity(activity: MainActivity) {
        if (currentActivity === activity) {
            currentActivity = null
            unregisterProximityListener()
        }
    }

    fun detachEngine(engine: FlutterEngine) {
        unregisterProximityListener()
        synchronized(stateLock) {
            if (boundEngine === engine) {
                boundEngine = null
                channel = null
                dartAodReady = false
            }
        }
    }

    private fun clearEngineReadiness(engine: FlutterEngine) {
        synchronized(stateLock) {
            if (readyEngineRef?.get() === engine) {
                readyEngineRef = null
            }
            if (boundEngine === engine) {
                dartAodReady = false
            }
        }
    }

    fun requeueWidgetCmd(cmd: String, markNotReady: Boolean) {
        synchronized(stateLock) {
            if (markNotReady) {
                dartAodReady = false
                readyEngineRef = null
            }
            pendingWidgetCmd = cmd
        }
    }

    private fun markDartReady(engine: FlutterEngine, flushPending: Boolean) {
        var autoAodToDeliver = false
        var cmdToDeliver: String? = null
        synchronized(stateLock) {
            if (boundEngine === engine) {
                dartAodReady = true
                readyEngineRef = WeakReference(engine)
                if (flushPending && channel != null) {
                    if (pendingAutoAod) {
                        pendingAutoAod = false
                        autoAodToDeliver = true
                    }
                    if (pendingWidgetCmd != null) {
                        cmdToDeliver = pendingWidgetCmd
                        pendingWidgetCmd = null
                    }
                }
            }
        }
        if (autoAodToDeliver) {
            notifyDartScreenOffTrigger()
        }
        if (cmdToDeliver != null) {
            deliverOrQueueWidgetCmd(cmdToDeliver)
        }
    }

    fun notifyDartScreenOffTrigger() {
        val ch = synchronized(stateLock) {
            if (dartAodReady && channel != null) {
                channel
            } else {
                pendingAutoAod = true
                null
            }
        } ?: return

        mainHandler.post {
            val activeCh = synchronized(stateLock) {
                if (dartAodReady && channel === ch) {
                    ch
                } else {
                    pendingAutoAod = true
                    null
                }
            } ?: return@post
            try {
                activeCh.invokeMethod(
                    "onScreenOffTrigger",
                    null,
                    object : MethodChannel.Result {
                        override fun success(result: Any?) {
                            if (result == false) {
                                appContext?.let { setInAodMode(it, false) }
                                currentActivity?.clearAodWindowFlags()
                            }
                        }

                        override fun error(
                            errorCode: String,
                            errorMessage: String?,
                            errorDetails: Any?,
                        ) {
                            appContext?.let { setInAodMode(it, false) }
                            currentActivity?.clearAodWindowFlags()
                            synchronized(stateLock) {
                                pendingAutoAod = true
                            }
                        }

                        override fun notImplemented() {
                            appContext?.let { setInAodMode(it, false) }
                            currentActivity?.clearAodWindowFlags()
                            synchronized(stateLock) {
                                dartAodReady = false
                                readyEngineRef = null
                                pendingAutoAod = true
                            }
                        }
                    },
                )
            } catch (_: Throwable) {
                synchronized(stateLock) {
                    pendingAutoAod = true
                }
            }
        }
    }

    fun deliverOrQueueWidgetCmd(cmd: String) {
        val ch = synchronized(stateLock) {
            if (dartAodReady && channel != null) {
                channel
            } else {
                pendingWidgetCmd = cmd
                null
            }
        } ?: return

        mainHandler.post {
            val activeCh = synchronized(stateLock) {
                if (dartAodReady && channel === ch) {
                    ch
                } else {
                    pendingWidgetCmd = cmd
                    null
                }
            } ?: return@post
            try {
                activeCh.invokeMethod(
                    "onWidgetAction",
                    mapOf("cmd" to cmd),
                    object : MethodChannel.Result {
                        override fun success(result: Any?) {}

                        override fun error(
                            errorCode: String,
                            errorMessage: String?,
                            errorDetails: Any?,
                        ) {
                            synchronized(stateLock) {
                                pendingWidgetCmd = cmd
                            }
                        }

                        override fun notImplemented() {
                            synchronized(stateLock) {
                                dartAodReady = false
                                readyEngineRef = null
                                pendingWidgetCmd = cmd
                            }
                        }
                    },
                )
            } catch (_: Throwable) {
                synchronized(stateLock) {
                    pendingWidgetCmd = cmd
                }
            }
        }
    }

    private fun unregisterProximityListener() {
        val l: SensorEventListener?
        val sm: SensorManager?
        synchronized(stateLock) {
            l = proximityListener
            sm = proximitySensorManager
            proximityListener = null
            proximitySensorManager = null
        }
        if (l != null && sm != null) {
            try {
                sm.unregisterListener(l)
            } catch (_: Throwable) {
            }
        }
    }

    fun bindEngine(ctx: Context, activity: MainActivity, engine: FlutterEngine) {
        val safeAppCtx = ctx.applicationContext
        appContext = safeAppCtx
        currentActivity = activity

        // Hydrate initial flags from SharedPreferences
        val prefs = safeAppCtx.getSharedPreferences(PolyAodRenderer.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.getString(PolyAodRenderer.KEY_STATE_JSON, null)?.let { raw ->
            try {
                val j = JSONObject(raw)
                autoScreenOffEnabled = j.optBoolean("autoScreenOff", false)
                autoChargingOnly = j.optBoolean("autoChargingOnly", false)
                isMusicPlaying = j.optBoolean("playing", false)
            } catch (_: Throwable) {
            }
        }
        syncScreenOffReceiver(safeAppCtx)

        val aodChannel = MethodChannel(engine.dartExecutor.binaryMessenger, "poly/aod")
        synchronized(stateLock) {
            boundEngine = engine
            channel = aodChannel
            // Stay not-ready on cold start or restarted/new engines; only preserve
            // readiness when re-attaching to the same live Dart isolate that already
            // initialized poly/aod.
            dartAodReady = (readyEngineRef?.get() === engine)
            if (lifecycleListeningEngineRef?.get() !== engine) {
                lifecycleListeningEngineRef = WeakReference(engine)
                engine.addEngineLifecycleListener(object : FlutterEngine.EngineLifecycleListener {
                    override fun onPreEngineRestart() {
                        clearEngineReadiness(engine)
                    }

                    override fun onEngineWillDestroy() {
                        clearEngineReadiness(engine)
                    }
                })
            }
        }
        aodChannel.setMethodCallHandler { call, result ->
            val appCtx = appContext ?: safeAppCtx
            if (call.method == "getCapabilities") {
                markDartReady(engine, flushPending = false)
            } else {
                markDartReady(engine, flushPending = true)
            }
            when (call.method) {
                "syncState" -> {
                    val stateJson = call.argument<String>("stateJson") ?: "{}"
                    try {
                        val j = JSONObject(stateJson)
                        autoScreenOffEnabled = j.optBoolean("autoScreenOff", false)
                        autoChargingOnly = j.optBoolean("autoChargingOnly", false)
                        isMusicPlaying = j.optBoolean("playing", false)
                    } catch (_: Throwable) {
                    }
                    appCtx.getSharedPreferences(PolyAodRenderer.PREFS_NAME, Context.MODE_PRIVATE)
                        .edit()
                        .putString(PolyAodRenderer.KEY_STATE_JSON, stateJson)
                        .apply()
                    syncScreenOffReceiver(appCtx)
                    PolyAodWidgetProvider.updateAllWidgets(appCtx)
                    result.success(true)
                }
                "enterAodMode" -> {
                    val b = (call.argument<Double>("brightness") ?: 0.12).toFloat()
                    setInAodMode(appCtx, true)
                    currentActivity?.applyAodWindowFlags(b)
                    result.success(true)
                }
                "setAodBrightness" -> {
                    val b = (call.argument<Double>("brightness") ?: 0.12).toFloat()
                    currentActivity?.setWindowBrightnessOnly(b)
                    result.success(true)
                }
                "exitAodMode" -> {
                    setInAodMode(appCtx, false)
                    currentActivity?.clearAodWindowFlags()
                    result.success(true)
                }
                "clearAodState" -> {
                    autoScreenOffEnabled = false
                    isMusicPlaying = false
                    setInAodMode(appCtx, false)
                    synchronized(stateLock) {
                        pendingAutoAod = false
                        pendingWidgetCmd = null
                    }
                    currentActivity?.clearAodWindowFlags()
                    appCtx.getSharedPreferences(PolyAodRenderer.PREFS_NAME, Context.MODE_PRIVATE)
                        .edit()
                        .remove(PolyAodRenderer.KEY_STATE_JSON)
                        .commit()
                    for (name in listOf("aod_cover.png", "aod_cover.png.tmp", "aod_avatar.png", "aod_avatar.png.tmp")) {
                        try {
                            val f = File(appCtx.filesDir, name)
                            if (f.exists()) f.delete()
                        } catch (_: Throwable) {
                        }
                    }
                    syncScreenOffReceiver(appCtx)
                    PolyAodWidgetProvider.updateAllWidgets(appCtx)
                    result.success(true)
                }
                "getCapabilities" -> {
                    val canOverlay = Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
                        Settings.canDrawOverlays(appCtx)
                    val mgr = AppWidgetManager.getInstance(appCtx)
                    val canPin = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        mgr.isRequestPinAppWidgetSupported
                    val widgetCount = try {
                        mgr.getAppWidgetIds(ComponentName(appCtx, PolyAodWidgetProvider::class.java)).size
                    } catch (_: Throwable) {
                        0
                    }
                    val (cmd, autoAod) = synchronized(stateLock) {
                        val c = pendingWidgetCmd
                        pendingWidgetCmd = null
                        val a = pendingAutoAod
                        pendingAutoAod = false
                        c to a
                    }
                    result.success(
                        mapOf(
                            "canDrawOverlays" to canOverlay,
                            "canPinWidget" to canPin,
                            "widgetCount" to widgetCount,
                            "filesDir" to appCtx.filesDir.absolutePath,
                            "pendingWidgetCmd" to cmd,
                            "pendingAutoAod" to autoAod,
                        ),
                    )
                }
                "requestOverlayPermission" -> {
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            appCtx.startActivity(
                                Intent(
                                    Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                    Uri.parse("package:${appCtx.packageName}"),
                                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                            )
                        }
                        result.success(true)
                    } catch (_: Throwable) {
                        try {
                            appCtx.startActivity(
                                Intent(
                                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                    Uri.parse("package:${appCtx.packageName}"),
                                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                            )
                            result.success(true)
                        } catch (_: Throwable) {
                            result.success(false)
                        }
                    }
                }
                "openDreamSettings" -> {
                    val opened = launchFirstAvailableIntent(
                        appCtx,
                        Intent(Settings.ACTION_DREAM_SETTINGS),
                        Intent(Settings.ACTION_DISPLAY_SETTINGS),
                    )
                    result.success(opened)
                }
                "openDisplaySettings" -> {
                    val opened = launchFirstAvailableIntent(
                        appCtx,
                        Intent(Settings.ACTION_DISPLAY_SETTINGS),
                        Intent(Settings.ACTION_SETTINGS),
                    )
                    result.success(opened)
                }
                "requestPinWidget" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        try {
                            val mgr = AppWidgetManager.getInstance(appCtx)
                            if (mgr.isRequestPinAppWidgetSupported) {
                                val ok = mgr.requestPinAppWidget(
                                    ComponentName(appCtx, PolyAodWidgetProvider::class.java),
                                    null,
                                    null,
                                )
                                result.success(ok)
                            } else {
                                result.success(false)
                            }
                        } catch (_: Throwable) {
                            result.success(false)
                        }
                    } else {
                        result.success(false)
                    }
                }
                "saveAodImage" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val fileName = call.argument<String>("fileName")
                        ?.takeIf { it.isNotBlank() }
                        ?: "poly_aod_${System.currentTimeMillis()}.png"
                    if (bytes == null || bytes.isEmpty()) {
                        result.error("empty_bytes", "Image bytes are empty", null)
                    } else {
                        ioExecutor.execute {
                            try {
                                val savedUri = savePngToMediaStore(appCtx, bytes, fileName)
                                mainHandler.post { result.success(savedUri) }
                            } catch (t: Throwable) {
                                mainHandler.post {
                                    result.error("save_failed", t.message ?: "Failed to save image", null)
                                }
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        // Proximity sensor EventChannel for pocket / face-down 0% blackout
        EventChannel(engine.dartExecutor.binaryMessenger, "poly/aod_proximity")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    unregisterProximityListener()
                    val appCtx = appContext ?: safeAppCtx
                    val sm = appCtx.getSystemService(Context.SENSOR_SERVICE) as? SensorManager
                    val proximity = sm?.getDefaultSensor(Sensor.TYPE_PROXIMITY)
                    if (sm == null || proximity == null) {
                        events?.success(false)
                        return
                    }
                    val maxRange = proximity.maximumRange
                    val threshold = if (maxRange > 0f) min(5.0f, maxRange) else 5.0f
                    var lastNear: Boolean? = null
                    val l = object : SensorEventListener {
                        override fun onSensorChanged(event: SensorEvent?) {
                            val dist = event?.values?.firstOrNull() ?: return
                            val isNear = dist >= 0f && dist < threshold
                            if (lastNear != isNear) {
                                lastNear = isNear
                                events?.success(isNear)
                            }
                        }

                        override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}
                    }
                    val registered = try {
                        sm.registerListener(l, proximity, SensorManager.SENSOR_DELAY_NORMAL)
                    } catch (_: Throwable) {
                        false
                    }
                    if (registered) {
                        synchronized(stateLock) {
                            proximitySensorManager = sm
                            proximityListener = l
                        }
                    } else {
                        events?.success(false)
                    }
                }

                override fun onCancel(arguments: Any?) {
                    unregisterProximityListener()
                }
            })
    }

    private fun syncScreenOffReceiver(appCtx: Context) {
        val shouldListen = autoScreenOffEnabled || inAodMode
        if (shouldListen && !receiverRegistered) {
            try {
                val filter = IntentFilter(Intent.ACTION_SCREEN_OFF)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    appCtx.registerReceiver(screenOffReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
                } else {
                    appCtx.registerReceiver(screenOffReceiver, filter)
                }
                receiverRegistered = true
            } catch (_: Throwable) {
            }
        } else if (!shouldListen && receiverRegistered) {
            try {
                appCtx.unregisterReceiver(screenOffReceiver)
            } catch (_: Throwable) {
            }
            receiverRegistered = false
        }
    }

    private fun isDeviceCharging(context: Context): Boolean {
        return try {
            val sticky = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            val plugged = sticky?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
            plugged != 0
        } catch (_: Throwable) {
            false
        }
    }

    private fun launchFirstAvailableIntent(appCtx: Context, vararg intents: Intent): Boolean {
        for (i in intents) {
            try {
                i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                appCtx.startActivity(i)
                return true
            } catch (_: Throwable) {
            }
        }
        return false
    }

    @Suppress("DEPRECATION")
    private fun savePngToMediaStore(appCtx: Context, bytes: ByteArray, fileName: String): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = appCtx.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, fileName)
                put(MediaStore.Images.Media.MIME_TYPE, "image/png")
                put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/Poly Music AOD")
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("MediaStore insert returned null")
            try {
                val out = resolver.openOutputStream(uri)
                    ?: throw IllegalStateException("Cannot open MediaStore output stream")
                out.use { stream ->
                    stream.write(bytes)
                    stream.flush()
                }

                val done = ContentValues().apply {
                    put(MediaStore.Images.Media.IS_PENDING, 0)
                }
                resolver.update(uri, done, null, null)
                return uri.toString()
            } catch (t: Throwable) {
                try {
                    resolver.delete(uri, null, null)
                } catch (_: Throwable) {
                }
                throw t
            }
        } else {
            val picturesRoot = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES)
            val targetDir = File(picturesRoot, "Poly Music AOD")
            val dir = if (targetDir.exists() || targetDir.mkdirs()) {
                targetDir
            } else {
                File(appCtx.getExternalFilesDir(Environment.DIRECTORY_PICTURES), "Poly Music AOD").apply { mkdirs() }
            }
            val outFile = File(dir, fileName)
            if (outFile.canonicalFile.parentFile != dir.canonicalFile) {
                throw SecurityException("Invalid AOD output path")
            }
            FileOutputStream(outFile).use { out ->
                out.write(bytes)
                out.flush()
            }
            MediaScannerConnection.scanFile(
                appCtx,
                arrayOf(outFile.absolutePath),
                arrayOf("image/png"),
                null,
            )
            return outFile.absolutePath
        }
    }
}

private fun extractSigningCertDigests(pkgInfo: PackageInfo?): Set<String> {
    if (pkgInfo == null) return emptySet()
    val sigs: Array<Signature>? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
        pkgInfo.signingInfo?.apkContentsSigners
    } else {
        @Suppress("DEPRECATION")
        pkgInfo.signatures
    }
    if (sigs.isNullOrEmpty()) return emptySet()
    val out = HashSet<String>(sigs.size)
    for (sig in sigs) {
        val digest = MessageDigest.getInstance("SHA-256").digest(sig.toByteArray())
        out.add(digest.joinToString("") { "%02x".format(it) })
    }
    return out
}

internal fun verifyUpdateApkMatchesSelf(context: Context, apkFile: File): Boolean {
    if (!apkFile.isFile) return false
    return try {
        val pm = context.packageManager
        val ownInfo: PackageInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.getPackageInfo(
                context.packageName,
                PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong()),
            )
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(context.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(context.packageName, PackageManager.GET_SIGNATURES)
        }
        val ownDigests = extractSigningCertDigests(ownInfo)
        if (ownDigests.isEmpty()) return false

        val archiveInfo: PackageInfo? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.getPackageArchiveInfo(
                apkFile.absolutePath,
                PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong()),
            )
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            @Suppress("DEPRECATION")
            pm.getPackageArchiveInfo(apkFile.absolutePath, PackageManager.GET_SIGNING_CERTIFICATES)
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageArchiveInfo(apkFile.absolutePath, PackageManager.GET_SIGNATURES)
        }
        if (archiveInfo == null || archiveInfo.packageName != context.packageName) {
            return false
        }
        val archiveDigests = extractSigningCertDigests(archiveInfo)
        archiveDigests.isNotEmpty() && archiveDigests == ownDigests
    } catch (_: Throwable) {
        false
    }
}

/**
 * Process-wide Android power & network reliability controller for audio playback.
 *
 * Backed by an object singleton so WifiLock, timed PARTIAL_WAKE_LOCK, and the
 * default NetworkCallback survive Activity recreation and backgrounding while
 * AudioService keeps the shared FlutterEngine alive.
 */
internal object PolyPowerNetHost {
    private const val CHANNEL_NAME = "poly.music/power_net"
    private const val WIFI_LOCK_TAG = "poly_music:playback_wifi"
    private const val WAKE_LOCK_TAG = "poly_music:playback_cpu"
    private const val WAKE_LOCK_TIMEOUT_MS = 10L * 60L * 1000L
    private const val WAKE_LOCK_RENEW_MS = 8L * 60L * 1000L

    private const val TRANSPORT_BIT_WIFI = 1 shl 0
    private const val TRANSPORT_BIT_CELLULAR = 1 shl 1
    private const val TRANSPORT_BIT_ETHERNET = 1 shl 2
    private const val TRANSPORT_BIT_VPN = 1 shl 3

    private val mainHandler = Handler(Looper.getMainLooper())
    private val stateLock = Any()

    @Volatile
    private var appContext: Context? = null

    @Volatile
    private var boundEngine: FlutterEngine? = null

    @Volatile
    private var channel: MethodChannel? = null

    private var lifecycleListeningEngineRef: WeakReference<FlutterEngine>? = null

    private var playbackActive: Boolean = false
    private var wifiLock: WifiManager.WifiLock? = null
    private var wakeLock: PowerManager.WakeLock? = null

    private var networkCallbackRegistered: Boolean = false
    private var registeredConnectivityManager: ConnectivityManager? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    private var hasSeenInitialNetwork: Boolean = false
    private var lastNetworkId: Long? = null
    private var lastTransportMask: Int? = null
    private var lastHasVpn: Boolean? = null
    private var lastLinkSignature: String? = null
    private var networkLostSinceLastAvailable: Boolean = false

    private val renewWakeLockRunnable = Runnable {
        val shouldRenew: Boolean
        synchronized(stateLock) {
            shouldRenew = playbackActive && boundEngine != null
            if (shouldRenew) {
                acquireLocksLocked()
            }
        }
        if (shouldRenew) {
            scheduleWakeLockRenew()
        }
    }

    fun bindEngine(ctx: Context, engine: FlutterEngine) {
        val safeAppCtx = ctx.applicationContext ?: ctx
        appContext = safeAppCtx

        val powerNetChannel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL_NAME)
        synchronized(stateLock) {
            boundEngine = engine
            channel = powerNetChannel
            if (lifecycleListeningEngineRef?.get() !== engine) {
                lifecycleListeningEngineRef = WeakReference(engine)
                engine.addEngineLifecycleListener(object : FlutterEngine.EngineLifecycleListener {
                    override fun onPreEngineRestart() {
                        releasePlaybackLocks()
                    }

                    override fun onEngineWillDestroy() {
                        teardownForEngine(engine)
                    }
                })
            }
        }

        powerNetChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "setPlaybackLocks" -> {
                    val active = when (val args = call.arguments) {
                        is Boolean -> args
                        is Map<*, *> -> args["active"] as? Boolean ?: false
                        else -> call.argument<Boolean>("active") ?: false
                    }
                    setPlaybackLocks(safeAppCtx, active)
                    result.success(true)
                }
                "isIgnoringBatteryOptimizations" -> {
                    val ignoring = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        try {
                            val pm = safeAppCtx.getSystemService(Context.POWER_SERVICE) as? PowerManager
                            pm?.isIgnoringBatteryOptimizations(safeAppCtx.packageName) ?: true
                        } catch (_: Throwable) {
                            true
                        }
                    } else {
                        true
                    }
                    result.success(ignoring)
                }
                "requestIgnoreBatteryOptimizations" -> {
                    var opened = false
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        try {
                            val direct = Intent(
                                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                                Uri.parse("package:${safeAppCtx.packageName}"),
                            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            safeAppCtx.startActivity(direct)
                            opened = true
                        } catch (_: Throwable) {
                            try {
                                val fallback = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                safeAppCtx.startActivity(fallback)
                                opened = true
                            } catch (_: Throwable) {
                                opened = false
                            }
                        }
                    } else {
                        opened = true
                    }
                    result.success(opened)
                }
                else -> result.notImplemented()
            }
        }

        registerDefaultNetworkCallbackIfNeeded(safeAppCtx)
    }

    fun onActivityDestroy() {
        val shouldReleaseIdle: Boolean
        synchronized(stateLock) {
            shouldReleaseIdle = !playbackActive
        }
        if (shouldReleaseIdle) {
            releasePlaybackLocks()
        }
    }

    private fun teardownForEngine(engine: FlutterEngine) {
        var shouldUnregisterNet = false
        synchronized(stateLock) {
            if (boundEngine === engine) {
                boundEngine = null
                channel = null
                playbackActive = false
                releaseLocksLocked()
                shouldUnregisterNet = true
            }
        }
        mainHandler.removeCallbacks(renewWakeLockRunnable)
        if (shouldUnregisterNet) {
            unregisterDefaultNetworkCallback()
        }
    }

    private fun setPlaybackLocks(ctx: Context, active: Boolean) {
        appContext = ctx.applicationContext ?: ctx
        synchronized(stateLock) {
            playbackActive = active
            if (active) {
                acquireLocksLocked()
            } else {
                releaseLocksLocked()
            }
        }
        if (active) {
            scheduleWakeLockRenew()
        } else {
            mainHandler.removeCallbacks(renewWakeLockRunnable)
        }
    }

    private fun releasePlaybackLocks() {
        mainHandler.removeCallbacks(renewWakeLockRunnable)
        synchronized(stateLock) {
            playbackActive = false
            releaseLocksLocked()
        }
    }

    private fun scheduleWakeLockRenew() {
        mainHandler.removeCallbacks(renewWakeLockRunnable)
        mainHandler.postDelayed(renewWakeLockRunnable, WAKE_LOCK_RENEW_MS)
    }

    private fun acquireLocksLocked() {
        val ctx = appContext ?: return
        try {
            if (wifiLock == null) {
                val wm = ctx.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                if (wm != null) {
                    val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                    } else {
                        @Suppress("DEPRECATION")
                        WifiManager.WIFI_MODE_FULL_HIGH_PERF
                    }
                    wifiLock = wm.createWifiLock(mode, WIFI_LOCK_TAG)?.apply {
                        setReferenceCounted(false)
                    }
                }
            }
            wifiLock?.let { wl ->
                if (!wl.isHeld) {
                    wl.acquire()
                }
            }
        } catch (_: Throwable) {
        }

        try {
            if (wakeLock == null) {
                val pm = ctx.getSystemService(Context.POWER_SERVICE) as? PowerManager
                if (pm != null) {
                    wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, WAKE_LOCK_TAG)?.apply {
                        setReferenceCounted(false)
                    }
                }
            }
            // Safely timed 10-minute acquisition, auto-renewed every 8 minutes while active.
            wakeLock?.acquire(WAKE_LOCK_TIMEOUT_MS)
        } catch (_: Throwable) {
        }
    }

    private fun releaseLocksLocked() {
        try {
            wifiLock?.let { wl ->
                if (wl.isHeld) {
                    wl.release()
                }
            }
        } catch (_: Throwable) {
        }
        try {
            wakeLock?.let { wl ->
                if (wl.isHeld) {
                    wl.release()
                }
            }
        } catch (_: Throwable) {
        }
    }

    private fun computeTransportMask(caps: NetworkCapabilities?): Int {
        if (caps == null) return 0
        var mask = 0
        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) mask = mask or TRANSPORT_BIT_WIFI
        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) mask = mask or TRANSPORT_BIT_CELLULAR
        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) mask = mask or TRANSPORT_BIT_ETHERNET
        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) mask = mask or TRANSPORT_BIT_VPN
        return mask
    }

    private fun computeLinkSignature(lp: LinkProperties?): String? {
        if (lp == null) return null
        val iface = lp.interfaceName.orEmpty()
        val proxyHost = lp.httpProxy?.host.orEmpty()
        val proxyPort = lp.httpProxy?.port ?: -1
        val dns = lp.dnsServers
            .mapNotNull { it.hostAddress }
            .sorted()
            .joinToString(",")
        return "$iface|$proxyHost:$proxyPort|$dns"
    }

    private fun registerDefaultNetworkCallbackIfNeeded(ctx: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        synchronized(stateLock) {
            if (networkCallbackRegistered) return
            val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
            hasSeenInitialNetwork = false
            lastNetworkId = null
            lastTransportMask = null
            lastHasVpn = null
            lastLinkSignature = null
            networkLostSinceLastAvailable = false

            val cb = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    val netId = network.networkHandle
                    val caps = try {
                        cm.getNetworkCapabilities(network)
                    } catch (_: Throwable) {
                        null
                    }
                    val lp = try {
                        cm.getLinkProperties(network)
                    } catch (_: Throwable) {
                        null
                    }
                    val transportMask = if (caps != null) computeTransportMask(caps) else null
                    val hasVpn = caps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                    val linkSig = computeLinkSignature(lp)

                    var notifyReason: String? = null
                    synchronized(stateLock) {
                        if (!hasSeenInitialNetwork) {
                            hasSeenInitialNetwork = true
                            lastNetworkId = netId
                            if (transportMask != null) lastTransportMask = transportMask
                            if (hasVpn != null) lastHasVpn = hasVpn
                            if (linkSig != null) lastLinkSignature = linkSig
                            networkLostSinceLastAvailable = false
                        } else {
                            val wasLost = networkLostSinceLastAvailable
                            val switched = lastNetworkId != null && lastNetworkId != netId
                            lastNetworkId = netId
                            if (transportMask != null) lastTransportMask = transportMask
                            if (hasVpn != null) lastHasVpn = hasVpn
                            if (linkSig != null) lastLinkSignature = linkSig
                            networkLostSinceLastAvailable = false
                            if (wasLost) {
                                notifyReason = "reconnected"
                            } else if (switched) {
                                notifyReason = "network_switched"
                            }
                        }
                    }
                    notifyReason?.let { emitNetworkChanged(it, transportMask ?: 0, hasVpn ?: false) }
                }

                override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) {
                    val netId = network.networkHandle
                    val transportMask = computeTransportMask(networkCapabilities)
                    val hasVpn = networkCapabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)

                    var notifyReason: String? = null
                    synchronized(stateLock) {
                        if (!hasSeenInitialNetwork) {
                            hasSeenInitialNetwork = true
                            lastNetworkId = netId
                            lastTransportMask = transportMask
                            lastHasVpn = hasVpn
                            networkLostSinceLastAvailable = false
                        } else if (lastTransportMask == null || lastHasVpn == null) {
                            lastNetworkId = netId
                            lastTransportMask = transportMask
                            lastHasVpn = hasVpn
                        } else {
                            val vpnChanged = hasVpn != lastHasVpn
                            val transportChanged = transportMask != lastTransportMask
                            val netChanged = lastNetworkId != null && lastNetworkId != netId
                            lastNetworkId = netId
                            lastTransportMask = transportMask
                            lastHasVpn = hasVpn
                            if (vpnChanged) {
                                notifyReason = "vpn_changed"
                            } else if (transportChanged || netChanged) {
                                notifyReason = "transport_changed"
                            }
                        }
                    }
                    notifyReason?.let { emitNetworkChanged(it, transportMask, hasVpn) }
                }

                override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                    val netId = network.networkHandle
                    val linkSig = computeLinkSignature(linkProperties) ?: return
                    var notifyReason: String? = null
                    var transportMask = 0
                    var hasVpn = false
                    synchronized(stateLock) {
                        if (!hasSeenInitialNetwork || lastLinkSignature == null) {
                            lastLinkSignature = linkSig
                        } else if (lastNetworkId == netId && linkSig != lastLinkSignature) {
                            lastLinkSignature = linkSig
                            transportMask = lastTransportMask ?: 0
                            hasVpn = lastHasVpn ?: false
                            notifyReason = "link_changed"
                        }
                    }
                    notifyReason?.let { emitNetworkChanged(it, transportMask, hasVpn) }
                }

                override fun onLost(network: Network) {
                    val netId = network.networkHandle
                    synchronized(stateLock) {
                        // Only mark lost when the currently active default network drops;
                        // during make-before-break handoff onAvailable(new) precedes onLost(old).
                        if (lastNetworkId == null || lastNetworkId == netId) {
                            networkLostSinceLastAvailable = true
                        }
                    }
                }
            }

            try {
                cm.registerDefaultNetworkCallback(cb)
                registeredConnectivityManager = cm
                networkCallback = cb
                networkCallbackRegistered = true
            } catch (_: Throwable) {
                registeredConnectivityManager = null
                networkCallback = null
                networkCallbackRegistered = false
            }
        }
    }

    private fun unregisterDefaultNetworkCallback() {
        val cm: ConnectivityManager?
        val cb: ConnectivityManager.NetworkCallback?
        synchronized(stateLock) {
            cm = registeredConnectivityManager
            cb = networkCallback
            registeredConnectivityManager = null
            networkCallback = null
            networkCallbackRegistered = false
            hasSeenInitialNetwork = false
            lastNetworkId = null
            lastTransportMask = null
            lastHasVpn = null
            lastLinkSignature = null
            networkLostSinceLastAvailable = false
        }
        if (cm != null && cb != null) {
            try {
                cm.unregisterNetworkCallback(cb)
            } catch (_: Throwable) {
            }
        }
    }

    private fun emitNetworkChanged(reason: String, transportMask: Int, hasVpn: Boolean) {
        val payload = mapOf(
            "reason" to reason,
            "transportMask" to transportMask,
            "vpn" to hasVpn,
        )
        mainHandler.post {
            val ch = synchronized(stateLock) { channel } ?: return@post
            try {
                ch.invokeMethod("onNetworkChanged", payload)
            } catch (_: Throwable) {
            }
        }
    }
}
