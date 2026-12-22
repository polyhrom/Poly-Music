package com.polyhrom.poly_music

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.View
import android.widget.RemoteViews
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import kotlin.math.roundToInt

class PolyAodWidgetProvider : AppWidgetProvider() {
    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        renderAndPushAsync(context.applicationContext, appWidgetIds)
    }

    override fun onAppWidgetOptionsChanged(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        newOptions: Bundle,
    ) {
        super.onAppWidgetOptionsChanged(context, appWidgetManager, appWidgetId, newOptions)
        renderAndPushAsync(context.applicationContext, intArrayOf(appWidgetId))
    }

    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        if (intent.action == ACTION_AOD_WIDGET) {
            val cmd = intent.getStringExtra(EXTRA_CMD) ?: return
            handleTransportAction(context.applicationContext, cmd)
        }
    }

    private fun handleTransportAction(appContext: Context, cmd: String) {
        val engine = FlutterEngineCache.getInstance().get("audio_service_engine")
        if (engine != null) {
            Handler(Looper.getMainLooper()).post {
                try {
                    MethodChannel(engine.dartExecutor.binaryMessenger, "poly/aod")
                        .invokeMethod("onWidgetAction", mapOf("cmd" to cmd))
                } catch (_: Throwable) {
                }
            }
            return
        }
        try {
            appContext.startActivity(
                Intent(appContext, MainActivity::class.java)
                    .putExtra("poly_widget_cmd", cmd)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            )
        } catch (_: Throwable) {
        }
    }

    companion object {
        const val ACTION_AOD_WIDGET = "com.polyhrom.poly_music.AOD_WIDGET_ACTION"
        private const val EXTRA_CMD = "cmd"
        private val renderExecutor = Executors.newSingleThreadExecutor()

        fun updateAllWidgets(context: Context) {
            val appCtx = context.applicationContext
            val mgr = AppWidgetManager.getInstance(appCtx)
            val ids = try {
                mgr.getAppWidgetIds(ComponentName(appCtx, PolyAodWidgetProvider::class.java))
            } catch (_: Throwable) {
                IntArray(0)
            }
            if (ids.isEmpty()) return
            renderAndPushAsync(appCtx, ids)
        }

        private fun renderAndPushAsync(appCtx: Context, ids: IntArray) {
            if (ids.isEmpty()) return
            renderExecutor.execute {
                try {
                    val mgr = AppWidgetManager.getInstance(appCtx)
                    val snap = PolyAodRenderer.loadSnapshot(appCtx)
                    val density = appCtx.resources.displayMetrics.density.coerceIn(1.5f, 3.0f)

                    val openIntent = Intent(appCtx, MainActivity::class.java).apply {
                        flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
                    }
                    val openPi = PendingIntent.getActivity(
                        appCtx,
                        9100,
                        openIntent,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                    )

                    fun cmdPendingIntent(reqCode: Int, cmd: String): PendingIntent {
                        val bcast = Intent(appCtx, PolyAodWidgetProvider::class.java).apply {
                            action = ACTION_AOD_WIDGET
                            putExtra(EXTRA_CMD, cmd)
                        }
                        return PendingIntent.getBroadcast(
                            appCtx,
                            reqCode,
                            bcast,
                            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                        )
                    }

                    val prevPi = cmdPendingIntent(9101, "prev")
                    val playPi = cmdPendingIntent(9102, "play_pause")
                    val nextPi = cmdPendingIntent(9103, "next")
                    val likePi = cmdPendingIntent(9104, "like")

                    for (id in ids) {
                        val opts = mgr.getAppWidgetOptions(id)
                        val minWdp = opts.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 250).coerceAtLeast(140)
                        val maxHdp = opts.getInt(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT, 125).coerceAtLeast(88)
                        val targetW = (minWdp * density).roundToInt().coerceIn(320, 560)
                        val targetH = (maxHdp * density).roundToInt().coerceIn(176, 280)

                        val bmp = PolyAodRenderer.renderWidgetBitmap(appCtx, targetW, targetH)
                        val views = RemoteViews(appCtx.packageName, R.layout.poly_aod_widget)
                        views.setImageViewBitmap(R.id.aod_widget_canvas, bmp)
                        views.setOnClickPendingIntent(R.id.aod_hit_open, openPi)

                        if (snap.showControls) {
                            views.setViewVisibility(R.id.aod_transport_row, View.VISIBLE)
                            views.setOnClickPendingIntent(R.id.aod_hit_open_sub, openPi)
                            views.setOnClickPendingIntent(R.id.aod_hit_prev, prevPi)
                            views.setOnClickPendingIntent(R.id.aod_hit_play, playPi)
                            views.setOnClickPendingIntent(R.id.aod_hit_next, nextPi)
                            views.setOnClickPendingIntent(R.id.aod_hit_like, likePi)
                        } else {
                            views.setViewVisibility(R.id.aod_transport_row, View.GONE)
                        }

                        mgr.updateAppWidget(id, views)
                    }
                } catch (_: Throwable) {
                }
            }
        }
    }
}
