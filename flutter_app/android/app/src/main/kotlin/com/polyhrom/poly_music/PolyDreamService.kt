package com.polyhrom.poly_music

import android.app.KeyguardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.graphics.Canvas
import android.media.MediaMetadata
import android.media.browse.MediaBrowser
import android.media.session.MediaController
import android.media.session.PlaybackState
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.service.dreams.DreamService
import android.view.GestureDetector
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import kotlin.math.abs

class PolyDreamService : DreamService() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var dreamView: PolyDreamView? = null
    private var mediaBrowser: MediaBrowser? = null
    private var mediaController: MediaController? = null
    private var liveTitle: String? = null
    private var liveArtist: String? = null
    private var liveDurationSec: Int? = null
    private var livePlaying: Boolean? = null
    private var livePositionSec: Int? = null
    private var livePosUpdatedMs: Long = 0L
    private var running = false
    private var currentTickerDelayMs = 1000L
    private val startElapsedMs = SystemClock.elapsedRealtime()

    private fun wakeTickerIfIdle() {
        dreamView?.invalidate()
        if (running && currentTickerDelayMs > 80L) {
            mainHandler.removeCallbacks(frameTicker)
            mainHandler.post(frameTicker)
        }
    }

    private val prefsListener = SharedPreferences.OnSharedPreferenceChangeListener { _, _ ->
        wakeTickerIfIdle()
    }

    private val mediaCallback = object : MediaController.Callback() {
        override fun onMetadataChanged(metadata: MediaMetadata?) {
            liveTitle = metadata?.getString(MediaMetadata.METADATA_KEY_TITLE)
            liveArtist = metadata?.getString(MediaMetadata.METADATA_KEY_ARTIST)
            val durMs = metadata?.getLong(MediaMetadata.METADATA_KEY_DURATION) ?: 0L
            liveDurationSec = if (durMs > 0L) (durMs / 1000L).toInt() else null
            dreamView?.invalidate()
        }

        override fun onPlaybackStateChanged(state: PlaybackState?) {
            if (state != null) {
                livePlaying = state.state == PlaybackState.STATE_PLAYING ||
                    state.state == PlaybackState.STATE_BUFFERING
                livePositionSec = (state.position.coerceAtLeast(0L) / 1000L).toInt()
                livePosUpdatedMs = System.currentTimeMillis()
            }
            wakeTickerIfIdle()
        }
    }

    private val frameTicker = object : Runnable {
        override fun run() {
            if (!running) return
            val v = dreamView
            v?.invalidate()
            val snap = mergedSnapshot()
            val nextDelayMs = when (snap.mode) {
                "zoetropeVinyl" -> {
                    if (snap.playing || PolyAodRenderer.isZoetropeSpinning()) 16L else 1000L
                }
                "dotMatrix" -> {
                    if (snap.playing) 33L else 1000L
                }
                else -> {
                    val needsSmoothAnim = snap.playing && (
                        snap.logoVariant == "classic" ||
                            snap.logoVariant == "pulse" ||
                            snap.logoVariant == "prism" ||
                            snap.vinylCoverInTrack
                        )
                    if (needsSmoothAnim) 80L else 1000L
                }
            }
            currentTickerDelayMs = nextDelayMs
            mainHandler.postDelayed(this, nextDelayMs)
        }
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        isInteractive = true
        isFullscreen = true
        isScreenBright = false

        val baseSnap = PolyAodRenderer.loadSnapshot(this)
        window?.let { win ->
            val lp = win.attributes
            lp.screenBrightness = baseSnap.brightness.coerceIn(0.05f, 0.25f)
            win.attributes = lp
            win.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            val ctrl = WindowCompat.getInsetsController(win, win.decorView)
            ctrl.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            ctrl.hide(WindowInsetsCompat.Type.systemBars())
        }

        val view = PolyDreamView(this)
        dreamView = view
        setContentView(view)
    }

    override fun onDreamingStarted() {
        super.onDreamingStarted()
        running = true
        getSharedPreferences(PolyAodRenderer.PREFS_NAME, Context.MODE_PRIVATE)
            .registerOnSharedPreferenceChangeListener(prefsListener)
        connectMediaSession()
        mainHandler.removeCallbacks(frameTicker)
        mainHandler.post(frameTicker)
    }

    override fun onDreamingStopped() {
        running = false
        mainHandler.removeCallbacks(frameTicker)
        try {
            getSharedPreferences(PolyAodRenderer.PREFS_NAME, Context.MODE_PRIVATE)
                .unregisterOnSharedPreferenceChangeListener(prefsListener)
        } catch (_: Throwable) {
        }
        disconnectMediaSession()
        super.onDreamingStopped()
    }

    override fun onDetachedFromWindow() {
        running = false
        mainHandler.removeCallbacks(frameTicker)
        disconnectMediaSession()
        dreamView = null
        super.onDetachedFromWindow()
    }

    private fun connectMediaSession() {
        disconnectMediaSession()
        try {
            val comp = ComponentName(packageName, "com.ryanheise.audioservice.AudioService")
            val browser = MediaBrowser(
                this,
                comp,
                object : MediaBrowser.ConnectionCallback() {
                    override fun onConnected() {
                        val b = mediaBrowser ?: return
                        if (!b.isConnected) return
                        try {
                            val ctrl = MediaController(this@PolyDreamService, b.sessionToken)
                            mediaController = ctrl
                            ctrl.registerCallback(mediaCallback)
                            mediaCallback.onMetadataChanged(ctrl.metadata)
                            mediaCallback.onPlaybackStateChanged(ctrl.playbackState)
                        } catch (_: Throwable) {
                        }
                    }
                },
                null,
            )
            mediaBrowser = browser
            browser.connect()
        } catch (_: Throwable) {
        }
    }

    private fun disconnectMediaSession() {
        try {
            mediaController?.unregisterCallback(mediaCallback)
        } catch (_: Throwable) {
        }
        mediaController = null
        try {
            mediaBrowser?.disconnect()
        } catch (_: Throwable) {
        }
        mediaBrowser = null
    }

    private fun mergedSnapshot(): AodSnapshot {
        val base = PolyAodRenderer.loadSnapshot(this)
        return base.copy(
            title = liveTitle?.takeIf { it.isNotBlank() } ?: base.title,
            artist = liveArtist?.takeIf { it.isNotBlank() } ?: base.artist,
            durationSec = liveDurationSec ?: base.durationSec,
            playing = livePlaying ?: base.playing,
            positionSec = livePositionSec ?: base.positionSec,
            positionUpdatedAtMs = if (livePosUpdatedMs > 0L) livePosUpdatedMs else base.positionUpdatedAtMs,
        )
    }

    private fun isDeviceLocked(): Boolean {
        return try {
            val km = getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager ?: return true
            km.isKeyguardLocked
        } catch (_: Throwable) {
            true
        }
    }

    private fun dispatchTransport(cmd: String) {
        if (cmd == "like" && isDeviceLocked()) {
            return
        }
        val engine = FlutterEngineCache.getInstance().get("audio_service_engine")
        if (engine != null) {
            mainHandler.post {
                try {
                    MethodChannel(engine.dartExecutor.binaryMessenger, "poly/aod")
                        .invokeMethod("onWidgetAction", mapOf("cmd" to cmd))
                } catch (_: Throwable) {
                }
            }
            return
        }
        val tc = mediaController?.transportControls
        if (tc != null) {
            when (cmd) {
                "prev" -> tc.skipToPrevious()
                "next" -> tc.skipToNext()
                "play_pause" -> {
                    val isPlaying = mergedSnapshot().playing
                    if (isPlaying) tc.pause() else tc.play()
                }
            }
            return
        }
        // Cold fallback: wake Poly Music and exit screensaver
        try {
            startActivity(
                Intent(this, MainActivity::class.java)
                    .putExtra(MainActivity.EXTRA_WIDGET_CMD, cmd)
                    .putExtra(MainActivity.EXTRA_INTERNAL_NONCE, MainActivity.internalIntentNonce)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            )
        } catch (_: Throwable) {
        }
        finish()
    }

    private inner class PolyDreamView(context: Context) : View(context) {
        private var hits = DreamHitRegions()
        private var downX = 0f
        private var downY = 0f

        private val detector = GestureDetector(
            context,
            object : GestureDetector.SimpleOnGestureListener() {
                override fun onDown(e: MotionEvent): Boolean {
                    downX = e.x
                    downY = e.y
                    return true
                }

                override fun onSingleTapUp(e: MotionEvent): Boolean {
                    val x = e.x
                    val y = e.y
                    when {
                        hits.prevRect?.contains(x, y) == true -> dispatchTransport("prev")
                        hits.playRect?.contains(x, y) == true -> dispatchTransport("play_pause")
                        hits.nextRect?.contains(x, y) == true -> dispatchTransport("next")
                        hits.likeRect?.contains(x, y) == true -> {
                            if (!isDeviceLocked()) {
                                dispatchTransport("like")
                            }
                        }
                        else -> finish()
                    }
                    return true
                }

                override fun onFling(
                    e1: MotionEvent?,
                    e2: MotionEvent,
                    velocityX: Float,
                    velocityY: Float,
                ): Boolean {
                    val dy = e2.y - (e1?.y ?: downY)
                    val dx = e2.x - (e1?.x ?: downX)
                    val swipePx = 56f * resources.displayMetrics.density
                    if (dy < -swipePx && abs(dy) > abs(dx)) {
                        finish()
                        return true
                    }
                    return false
                }
            },
        )

        override fun onTouchEvent(event: MotionEvent): Boolean {
            return detector.onTouchEvent(event) || super.onTouchEvent(event)
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val phaseSec = (SystemClock.elapsedRealtime() - startElapsedMs).toDouble() / 1000.0
            hits = PolyAodRenderer.renderDream(
                context = context,
                canvas = canvas,
                width = width,
                height = height,
                snap = mergedSnapshot(),
                phaseSec = phaseSec,
            )
        }
    }
}
