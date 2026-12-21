package com.polyhrom.poly_music

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.plugin.common.EventChannel
import java.io.File
import java.io.FileInputStream
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

internal object OtaDownloadBus {
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var eventSink: EventChannel.EventSink? = null

    @Volatile
    private var lastSnapshot: Map<String, Any?>? = null

    fun attachSink(sink: EventChannel.EventSink?) {
        eventSink = sink
        val snap = lastSnapshot
        if (sink != null && snap != null) {
            mainHandler.post {
                try {
                    eventSink?.success(snap)
                } catch (_: Throwable) {
                }
            }
        }
    }

    fun emit(payload: Map<String, Any?>) {
        lastSnapshot = payload
        mainHandler.post {
            try {
                eventSink?.success(payload)
            } catch (_: Throwable) {
            }
        }
    }

    fun currentSnapshot(): Map<String, Any?>? = lastSnapshot
}

class OtaDownloadService : Service() {
    companion object {
        const val ACTION_START = "com.polyhrom.poly_music.OTA_START"
        const val ACTION_CANCEL = "com.polyhrom.poly_music.OTA_CANCEL"

        const val EXTRA_URL = "url"
        const val EXTRA_SHA256 = "sha256"
        const val EXTRA_VERSION_NAME = "version_name"
        const val EXTRA_FILE_NAME = "file_name"
        const val EXTRA_AUTH_HEADER = "auth_header"

        private const val CHANNEL_PROGRESS = "poly_ota_progress"
        private const val CHANNEL_READY = "poly_updates"
        private const val NOTIF_ID_PROGRESS = 900101
        private const val NOTIF_ID_READY = 900102

        private const val CHUNK_BYTES = 1024 * 1024 // 1 MB Range chunks
        private const val MAX_BYTES = 180L * 1024L * 1024L
        private const val MAX_ATTEMPTS = 8
        private const val CONNECT_TIMEOUT_MS = 18000
        private const val READ_TIMEOUT_MS = 22000

        private val executor = Executors.newSingleThreadExecutor()
        private val cancelled = AtomicBoolean(false)

        @Volatile
        private var running = false

        fun start(
            context: Context,
            url: String,
            sha256: String,
            versionName: String,
            fileName: String,
            authHeader: String?,
        ) {
            val intent = Intent(context, OtaDownloadService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_URL, url)
                putExtra(EXTRA_SHA256, sha256)
                putExtra(EXTRA_VERSION_NAME, versionName)
                putExtra(EXTRA_FILE_NAME, fileName)
                if (!authHeader.isNullOrBlank()) {
                    putExtra(EXTRA_AUTH_HEADER, authHeader)
                }
            }
            ContextCompat.startForegroundService(context, intent)
        }

        fun cancel(context: Context) {
            cancelled.set(true)
            val intent = Intent(context, OtaDownloadService::class.java).apply {
                action = ACTION_CANCEL
            }
            try {
                context.startService(intent)
            } catch (_: Throwable) {
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action
        if (action == ACTION_CANCEL) {
            cancelled.set(true)
            clearProgressNotification()
            stopForegroundCompat()
            stopSelf()
            return START_NOT_STICKY
        }

        val url = intent?.getStringExtra(EXTRA_URL)?.trim().orEmpty()
        val sha256 = intent?.getStringExtra(EXTRA_SHA256)?.trim()?.lowercase().orEmpty()
        val versionName = intent?.getStringExtra(EXTRA_VERSION_NAME)?.trim().orEmpty()
        val rawName = intent?.getStringExtra(EXTRA_FILE_NAME)?.trim().orEmpty()
        val fileName = if (rawName.isNotEmpty() && !rawName.contains("/") && !rawName.contains("..")) {
            rawName
        } else {
            "poly-update.apk"
        }
        val authHeader = intent?.getStringExtra(EXTRA_AUTH_HEADER)?.trim()

        if (url.isEmpty() || sha256.length != 64) {
            stopSelf()
            return START_NOT_STICKY
        }

        ensureChannels()
        startForegroundCompat(
            buildProgressNotification(
                versionName = versionName,
                pct = -1,
                text = "Подготовка загрузки…",
            ),
        )

        if (running) {
            return START_NOT_STICKY
        }

        cancelled.set(false)
        running = true

        executor.execute {
            val wakeLock = acquireWakeLock()
            try {
                runDownload(
                    urlStr = url,
                    expectedSha256 = sha256,
                    versionName = versionName,
                    fileName = fileName,
                    authHeader = authHeader,
                )
            } finally {
                running = false
                try {
                    if (wakeLock?.isHeld == true) wakeLock.release()
                } catch (_: Throwable) {
                }
                stopForegroundCompat()
                stopSelf(startId)
            }
        }

        return START_NOT_STICKY
    }

    private fun acquireWakeLock(): PowerManager.WakeLock? {
        return try {
            val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return null
            pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "poly_music:ota_download").apply {
                setReferenceCounted(false)
                acquire(10 * 60 * 1000L)
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun startForegroundCompat(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIF_ID_PROGRESS,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
            )
        } else {
            startForeground(NOTIF_ID_PROGRESS, notification)
        }
    }

    private fun stopForegroundCompat() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        } catch (_: Throwable) {
        }
    }

    private fun ensureChannels() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        if (nm.getNotificationChannel(CHANNEL_PROGRESS) == null) {
            val ch = NotificationChannel(
                CHANNEL_PROGRESS,
                "Загрузка обновлений",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "Прогресс фоновой загрузки обновлений Poly Music"
                setShowBadge(false)
            }
            nm.createNotificationChannel(ch)
        }
        if (nm.getNotificationChannel(CHANNEL_READY) == null) {
            val ch = NotificationChannel(
                CHANNEL_READY,
                "Обновления",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Уведомления о готовых обновлениях Poly Music"
            }
            nm.createNotificationChannel(ch)
        }
    }

    private fun buildOpenAppPendingIntent(): PendingIntent {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
        return PendingIntent.getActivity(this, 901, openIntent, piFlags)
    }

    private fun buildCancelPendingIntent(): PendingIntent {
        val cancelIntent = Intent(this, OtaDownloadService::class.java).apply {
            action = ACTION_CANCEL
        }
        val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
        return PendingIntent.getService(this, 902, cancelIntent, piFlags)
    }

    private fun buildProgressNotification(
        versionName: String,
        pct: Int,
        text: String,
    ): Notification {
        val title = if (versionName.isNotEmpty()) {
            "Обновление Poly Music $versionName"
        } else {
            "Обновление Poly Music"
        }
        val builder = NotificationCompat.Builder(this, CHANNEL_PROGRESS)
            .setSmallIcon(R.drawable.ic_star_mono)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setContentIntent(buildOpenAppPendingIntent())
            .addAction(0, "Отмена", buildCancelPendingIntent())
        if (pct in 0..100) {
            builder.setProgress(100, pct, false)
        } else {
            builder.setProgress(0, 0, true)
        }
        return builder.build()
    }

    private fun updateProgressNotification(versionName: String, pct: Int, text: String) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        nm.notify(NOTIF_ID_PROGRESS, buildProgressNotification(versionName, pct, text))
    }

    private fun clearProgressNotification() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        nm.cancel(NOTIF_ID_PROGRESS)
    }

    private fun postReadyNotification(versionName: String, apkFile: File) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        nm.cancel(NOTIF_ID_PROGRESS)

        val uri = FileProvider.getUriForFile(this, "$packageName.ota_update_provider", apkFile)
        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
        val installPi = PendingIntent.getActivity(this, 903, installIntent, piFlags)

        val title = if (versionName.isNotEmpty()) {
            "Обновление Poly Music $versionName готово"
        } else {
            "Обновление Poly Music готово"
        }
        val notif = NotificationCompat.Builder(this, CHANNEL_READY)
            .setSmallIcon(R.drawable.ic_star_mono)
            .setContentTitle(title)
            .setContentText("Нажми, чтобы установить обновление")
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setContentIntent(installPi)
            .build()
        nm.notify(NOTIF_ID_READY, notif)
    }

    private fun runDownload(
        urlStr: String,
        expectedSha256: String,
        versionName: String,
        fileName: String,
        authHeader: String?,
    ) {
        val dir = File(filesDir, "ota_update").apply { mkdirs() }
        val finalFile = File(dir, fileName)
        val partFile = File(dir, "$fileName.part")
        val markerFile = File(dir, "$fileName.sha")

        // Reuse already-verified APK if present.
        if (finalFile.isFile && sha256Of(finalFile) == expectedSha256) {
            postReadyNotification(versionName, finalFile)
            OtaDownloadBus.emit(
                mapOf(
                    "state" to "ready",
                    "path" to finalFile.absolutePath,
                    "sha256" to expectedSha256,
                    "versionName" to versionName,
                ),
            )
            return
        }

        // Resume partial file only if it belongs to this exact target sha256.
        var pos = 0L
        if (partFile.isFile && markerFile.isFile && markerFile.readText().trim() == expectedSha256) {
            pos = partFile.length().coerceAtMost(MAX_BYTES)
        } else {
            partFile.delete()
            markerFile.writeText(expectedSha256)
        }

        var total: Long? = null
        var lastUiNotifyMs = 0L
        var lastPct = -1

        OtaDownloadBus.emit(
            mapOf(
                "state" to "downloading",
                "progress" to 0.0,
                "versionName" to versionName,
                "sha256" to expectedSha256,
            ),
        )

        try {
            RandomAccessFile(partFile, "rw").use { raf ->
                raf.seek(pos)
                while (total == null || pos < total!!) {
                    if (cancelled.get()) {
                        partFile.delete()
                        markerFile.delete()
                        clearProgressNotification()
                        OtaDownloadBus.emit(
                            mapOf(
                                "state" to "cancelled",
                                "versionName" to versionName,
                            ),
                        )
                        return
                    }

                    val end = pos + CHUNK_BYTES - 1L
                    var chunkBytes: ByteArray? = null

                    for (attempt in 0 until MAX_ATTEMPTS) {
                        if (cancelled.get()) break
                        if (attempt > 0) {
                            val pctNow = if (total != null && total!! > 0L) {
                                ((pos * 100L) / total!!).toInt().coerceIn(0, 100)
                            } else {
                                -1
                            }
                            updateProgressNotification(
                                versionName,
                                pctNow,
                                "Связь оборвалась, переподключаюсь…",
                            )
                            OtaDownloadBus.emit(
                                mapOf(
                                    "state" to "downloading",
                                    "progress" to (if (total != null && total!! > 0L) pos.toDouble() / total!!.toDouble() else 0.0),
                                    "retrying" to true,
                                    "versionName" to versionName,
                                    "sha256" to expectedSha256,
                                ),
                            )
                            try {
                                Thread.sleep((attempt * 1800L).coerceAtMost(9000L))
                            } catch (_: InterruptedException) {
                            }
                        }

                        var conn: HttpURLConnection? = null
                        try {
                            conn = (URL(urlStr).openConnection() as HttpURLConnection).apply {
                                instanceFollowRedirects = false
                                connectTimeout = CONNECT_TIMEOUT_MS
                                readTimeout = READ_TIMEOUT_MS
                                requestMethod = "GET"
                                setRequestProperty("Range", "bytes=$pos-$end")
                                if (!authHeader.isNullOrBlank()) {
                                    setRequestProperty("Authorization", authHeader)
                                }
                            }
                            val code = conn.responseCode
                            if (code == 206) {
                                val range = conn.getHeaderField("Content-Range").orEmpty().trim()
                                if (!range.startsWith("bytes $pos-")) continue
                                val parsedTotal = range.substringAfter('/', "").toLongOrNull()
                                if (parsedTotal == null || parsedTotal <= 0L || parsedTotal > MAX_BYTES) {
                                    throw IllegalStateException("size_limit")
                                }
                                total = parsedTotal
                                val data = readBounded(conn.inputStream, (CHUNK_BYTES * 2L))
                                if (data.isNotEmpty()) {
                                    chunkBytes = data
                                    break
                                }
                            } else if (code == 200 && pos == 0L) {
                                val cl = conn.contentLengthLong
                                if (cl > MAX_BYTES) throw IllegalStateException("size_limit")
                                val data = readBounded(conn.inputStream, MAX_BYTES)
                                total = data.size.toLong()
                                chunkBytes = data
                                break
                            } else if (code == 416 && pos > 0L) {
                                // Partial file already reached or passed EOF; restart cleanly.
                                pos = 0L
                                total = null
                                raf.setLength(0L)
                                raf.seek(0L)
                                break
                            }
                        } catch (_: Throwable) {
                            // Transient socket error -> retry next attempt.
                        } finally {
                            try {
                                conn?.disconnect()
                            } catch (_: Throwable) {
                            }
                        }
                    }

                    if (cancelled.get()) {
                        partFile.delete()
                        markerFile.delete()
                        clearProgressNotification()
                        OtaDownloadBus.emit(mapOf("state" to "cancelled", "versionName" to versionName))
                        return
                    }

                    if (chunkBytes == null) {
                        if (pos == 0L && total == null) continue
                        throw IllegalStateException("download_failed")
                    }
                    if (pos + chunkBytes.size > MAX_BYTES) {
                        throw IllegalStateException("size_limit")
                    }

                    raf.write(chunkBytes)
                    pos += chunkBytes.size

                    val t = total
                    if (t != null && t > 0L) {
                        val frac = (pos.toDouble() / t.toDouble()).coerceIn(0.0, 1.0)
                        val pct = (frac * 100.0).toInt().coerceIn(0, 100)
                        val now = SystemClock.elapsedRealtime()
                        if (pct != lastPct && (now - lastUiNotifyMs >= 260L || pct == 100)) {
                            lastPct = pct
                            lastUiNotifyMs = now
                            updateProgressNotification(versionName, pct, "Скачиваю… $pct%")
                            OtaDownloadBus.emit(
                                mapOf(
                                    "state" to "downloading",
                                    "progress" to frac,
                                    "versionName" to versionName,
                                    "sha256" to expectedSha256,
                                ),
                            )
                        }
                    }
                }
            }

            if (cancelled.get()) {
                partFile.delete()
                markerFile.delete()
                clearProgressNotification()
                OtaDownloadBus.emit(mapOf("state" to "cancelled", "versionName" to versionName))
                return
            }

            updateProgressNotification(versionName, -1, "Проверяю файл…")
            OtaDownloadBus.emit(
                mapOf(
                    "state" to "verifying",
                    "versionName" to versionName,
                    "sha256" to expectedSha256,
                ),
            )

            val gotSha = sha256Of(partFile)
            if (gotSha != expectedSha256) {
                partFile.delete()
                markerFile.delete()
                clearProgressNotification()
                OtaDownloadBus.emit(
                    mapOf(
                        "state" to "error",
                        "message" to "Файл повреждён при загрузке, попробуй ещё раз",
                        "versionName" to versionName,
                    ),
                )
                return
            }

            if (finalFile.exists()) finalFile.delete()
            if (!partFile.renameTo(finalFile)) {
                partFile.copyTo(finalFile, overwrite = true)
                partFile.delete()
            }
            markerFile.delete()

            postReadyNotification(versionName, finalFile)
            OtaDownloadBus.emit(
                mapOf(
                    "state" to "ready",
                    "path" to finalFile.absolutePath,
                    "sha256" to expectedSha256,
                    "versionName" to versionName,
                ),
            )
        } catch (_: Throwable) {
            clearProgressNotification()
            if (!cancelled.get()) {
                OtaDownloadBus.emit(
                    mapOf(
                        "state" to "error",
                        "message" to "Не удалось скачать обновление",
                        "versionName" to versionName,
                    ),
                )
            }
        }
    }

    private fun readBounded(stream: java.io.InputStream, maxLen: Long): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        val buf = ByteArray(32 * 1024)
        var total = 0L
        stream.use { input ->
            while (true) {
                if (cancelled.get()) return ByteArray(0)
                val n = input.read(buf)
                if (n <= 0) break
                total += n
                if (total > maxLen) throw IllegalStateException("chunk_limit")
                out.write(buf, 0, n)
            }
        }
        return out.toByteArray()
    }

    private fun sha256Of(file: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(64 * 1024)
        FileInputStream(file).use { fis ->
            while (true) {
                val n = fis.read(buf)
                if (n <= 0) break
                md.update(buf, 0, n)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }
}
