package com.polyhrom.poly_music

import android.content.ComponentName
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.support.v4.media.MediaBrowserCompat
import androidx.media.MediaBrowserServiceCompat
import com.ryanheise.audioservice.AudioService
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Exported MediaBrowserService gate for Android Auto, SystemUI, Bluetooth, and
 * Google Assistant.
 *
 * The underlying `com.ryanheise.audioservice.AudioService` is kept
 * `android:exported="false"` so arbitrary third-party apps can never bind to it
 * directly, while this service enforces strict UID + package allowlisting in
 * [onGetRoot] and proxies authorized sessions to the internal AudioService.
 */
class PolyAudioService : MediaBrowserServiceCompat() {
    companion object {
        private const val BROWSABLE_ROOT_ID = "root"
        private const val RECENT_ROOT_ID = "recent"
        private const val BLUETOOTH_UID = 1002
        private const val BACKEND_CONNECT_TIMEOUT_MS = 5000L

        private val SYSTEM_ALLOWED_PACKAGES = setOf(
            "android",
            "com.android.systemui",
            "com.android.bluetooth",
            "com.google.android.bluetooth",
        )

        private val TRUSTED_MEDIA_CLIENTS = setOf(
            "com.google.android.projection.gearhead",
            "com.google.android.googlequicksearchbox",
        )
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val pendingOps = mutableListOf<(MediaBrowserCompat?) -> Unit>()
    private var backendBrowser: MediaBrowserCompat? = null
    private var backendConnecting = false

    private fun isSystemPackage(pkg: String): Boolean {
        return try {
            val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.getApplicationInfo(pkg, PackageManager.ApplicationInfoFlags.of(0L))
            } else {
                @Suppress("DEPRECATION")
                packageManager.getApplicationInfo(pkg, 0)
            }
            (info.flags and (ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP)) != 0
        } catch (_: Throwable) {
            false
        }
    }

    internal fun isAllowedCaller(clientPackageName: String?, clientUid: Int): Boolean {
        if (clientUid == Process.myUid()) return true
        if (clientUid == Process.SYSTEM_UID) return true
        val pkg = clientPackageName?.trim().orEmpty()
        if (pkg.isEmpty()) return false
        val uidPackages = try {
            packageManager.getPackagesForUid(clientUid)
        } catch (_: Throwable) {
            null
        } ?: return false
        if (!uidPackages.contains(pkg)) return false
        if (pkg == packageName) return true
        if (pkg in SYSTEM_ALLOWED_PACKAGES) {
            if (clientUid == Process.SYSTEM_UID || clientUid == BLUETOOTH_UID) return true
            return isSystemPackage(pkg)
        }
        return pkg in TRUSTED_MEDIA_CLIENTS
    }

    private fun isCurrentCallerAllowed(): Boolean {
        val info = try {
            currentBrowserInfo
        } catch (_: Throwable) {
            return false
        }
        return isAllowedCaller(info.packageName, info.uid)
    }

    private fun flushPendingOps(browser: MediaBrowserCompat?) {
        val ops = pendingOps.toList()
        pendingOps.clear()
        for (op in ops) {
            try {
                op(browser)
            } catch (_: Throwable) {
            }
        }
    }

    private fun ensureBackendConnected(onReady: ((MediaBrowserCompat?) -> Unit)? = null) {
        val existing = backendBrowser
        if (existing != null && existing.isConnected) {
            if (sessionToken == null) {
                try {
                    sessionToken = existing.sessionToken
                } catch (_: Throwable) {
                }
            }
            onReady?.invoke(existing)
            return
        }
        if (onReady != null) {
            pendingOps.add(onReady)
        }
        if (backendConnecting) return
        backendConnecting = true
        val timeoutRunnable = Runnable {
            if (backendConnecting) {
                backendConnecting = false
                flushPendingOps(null)
            }
        }
        mainHandler.postDelayed(timeoutRunnable, BACKEND_CONNECT_TIMEOUT_MS)

        try {
            val browser = MediaBrowserCompat(
                applicationContext,
                ComponentName(applicationContext, AudioService::class.java),
                object : MediaBrowserCompat.ConnectionCallback() {
                    override fun onConnected() {
                        mainHandler.removeCallbacks(timeoutRunnable)
                        backendConnecting = false
                        val b = backendBrowser
                        if (b != null && b.isConnected) {
                            if (sessionToken == null) {
                                try {
                                    sessionToken = b.sessionToken
                                } catch (_: Throwable) {
                                }
                            }
                            flushPendingOps(b)
                        } else {
                            flushPendingOps(null)
                        }
                    }

                    override fun onConnectionSuspended() {
                        mainHandler.removeCallbacks(timeoutRunnable)
                        backendConnecting = false
                        flushPendingOps(null)
                    }

                    override fun onConnectionFailed() {
                        mainHandler.removeCallbacks(timeoutRunnable)
                        backendConnecting = false
                        backendBrowser = null
                        flushPendingOps(null)
                    }
                },
                null,
            )
            backendBrowser = browser
            browser.connect()
        } catch (_: Throwable) {
            mainHandler.removeCallbacks(timeoutRunnable)
            backendConnecting = false
            backendBrowser = null
            flushPendingOps(null)
        }
    }

    override fun onGetRoot(
        clientPackageName: String,
        clientUid: Int,
        rootHints: Bundle?,
    ): BrowserRoot? {
        if (!isAllowedCaller(clientPackageName, clientUid)) {
            return null
        }
        ensureBackendConnected()
        val isRecent = rootHints?.getBoolean(BrowserRoot.EXTRA_RECENT, false) == true
        return BrowserRoot(if (isRecent) RECENT_ROOT_ID else BROWSABLE_ROOT_ID, null)
    }

    override fun onLoadChildren(
        parentId: String,
        result: Result<MutableList<MediaBrowserCompat.MediaItem>>,
    ) {
        onLoadChildren(parentId, result, Bundle.EMPTY)
    }

    override fun onLoadChildren(
        parentId: String,
        result: Result<MutableList<MediaBrowserCompat.MediaItem>>,
        options: Bundle,
    ) {
        if (!isCurrentCallerAllowed()) {
            result.sendResult(mutableListOf())
            return
        }
        result.detach()
        val sent = AtomicBoolean(false)
        ensureBackendConnected { browser ->
            if (browser == null || !browser.isConnected) {
                if (sent.compareAndSet(false, true)) {
                    result.sendResult(mutableListOf())
                }
                return@ensureBackendConnected
            }
            lateinit var cb: MediaBrowserCompat.SubscriptionCallback
            cb = object : MediaBrowserCompat.SubscriptionCallback() {
                override fun onChildrenLoaded(
                    id: String,
                    children: MutableList<MediaBrowserCompat.MediaItem>,
                ) {
                    if (sent.compareAndSet(false, true)) {
                        try {
                            browser.unsubscribe(parentId, cb)
                        } catch (_: Throwable) {
                        }
                        result.sendResult(children)
                    }
                }

                override fun onChildrenLoaded(
                    id: String,
                    children: MutableList<MediaBrowserCompat.MediaItem>,
                    opts: Bundle,
                ) {
                    if (sent.compareAndSet(false, true)) {
                        try {
                            browser.unsubscribe(parentId, cb)
                        } catch (_: Throwable) {
                        }
                        result.sendResult(children)
                    }
                }

                override fun onError(id: String) {
                    if (sent.compareAndSet(false, true)) {
                        try {
                            browser.unsubscribe(parentId, cb)
                        } catch (_: Throwable) {
                        }
                        result.sendResult(mutableListOf())
                    }
                }

                override fun onError(id: String, opts: Bundle) {
                    if (sent.compareAndSet(false, true)) {
                        try {
                            browser.unsubscribe(parentId, cb)
                        } catch (_: Throwable) {
                        }
                        result.sendResult(mutableListOf())
                    }
                }
            }
            try {
                if (options.isEmpty) {
                    browser.subscribe(parentId, cb)
                } else {
                    browser.subscribe(parentId, options, cb)
                }
            } catch (_: Throwable) {
                if (sent.compareAndSet(false, true)) {
                    result.sendResult(mutableListOf())
                }
            }
        }
    }

    override fun onLoadItem(
        itemId: String,
        result: Result<MediaBrowserCompat.MediaItem>,
    ) {
        if (!isCurrentCallerAllowed()) {
            result.sendResult(null)
            return
        }
        result.detach()
        val sent = AtomicBoolean(false)
        ensureBackendConnected { browser ->
            if (browser == null || !browser.isConnected) {
                if (sent.compareAndSet(false, true)) {
                    result.sendResult(null)
                }
                return@ensureBackendConnected
            }
            try {
                browser.getItem(
                    itemId,
                    object : MediaBrowserCompat.ItemCallback() {
                        override fun onItemLoaded(item: MediaBrowserCompat.MediaItem?) {
                            if (sent.compareAndSet(false, true)) {
                                result.sendResult(item)
                            }
                        }

                        override fun onError(id: String) {
                            if (sent.compareAndSet(false, true)) {
                                result.sendResult(null)
                            }
                        }
                    },
                )
            } catch (_: Throwable) {
                if (sent.compareAndSet(false, true)) {
                    result.sendResult(null)
                }
            }
        }
    }

    override fun onSearch(
        query: String,
        extras: Bundle?,
        result: Result<MutableList<MediaBrowserCompat.MediaItem>>,
    ) {
        if (!isCurrentCallerAllowed()) {
            result.sendResult(mutableListOf())
            return
        }
        result.detach()
        val sent = AtomicBoolean(false)
        ensureBackendConnected { browser ->
            if (browser == null || !browser.isConnected) {
                if (sent.compareAndSet(false, true)) {
                    result.sendResult(mutableListOf())
                }
                return@ensureBackendConnected
            }
            try {
                browser.search(
                    query,
                    extras,
                    object : MediaBrowserCompat.SearchCallback() {
                        override fun onSearchResult(
                            q: String,
                            ex: Bundle?,
                            items: MutableList<MediaBrowserCompat.MediaItem>,
                        ) {
                            if (sent.compareAndSet(false, true)) {
                                result.sendResult(items)
                            }
                        }

                        override fun onError(q: String, ex: Bundle?) {
                            if (sent.compareAndSet(false, true)) {
                                result.sendResult(mutableListOf())
                            }
                        }
                    },
                )
            } catch (_: Throwable) {
                if (sent.compareAndSet(false, true)) {
                    result.sendResult(mutableListOf())
                }
            }
        }
    }

    override fun onDestroy() {
        mainHandler.removeCallbacksAndMessages(null)
        backendConnecting = false
        flushPendingOps(null)
        try {
            backendBrowser?.disconnect()
        } catch (_: Throwable) {
        }
        backendBrowser = null
        super.onDestroy()
    }
}
