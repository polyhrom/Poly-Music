package com.polyhrom.poly_music

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel

/**
 * Non-exported receiver for AOD AppWidget transport buttons.
 * Kept separate from the exported [PolyAodWidgetProvider] so 3rd-party apps
 * cannot broadcast [ACTION_AOD_WIDGET] to trigger playback controls or bypass
 * [MainActivity.EXTRA_INTERNAL_NONCE].
 */
class PolyWidgetActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION_AOD_WIDGET) return
        val cmd = intent.getStringExtra(EXTRA_CMD) ?: return
        if (cmd !in ALLOWED_CMDS) return
        handleTransportAction(context.applicationContext, cmd)
    }

    private fun handleTransportAction(appContext: Context, cmd: String) {
        val engine = FlutterEngineCache.getInstance().get("audio_service_engine")
        if (engine != null) {
            Handler(Looper.getMainLooper()).post {
                try {
                    MethodChannel(engine.dartExecutor.binaryMessenger, "poly/aod")
                        .invokeMethod(
                            "onWidgetAction",
                            mapOf("cmd" to cmd),
                            object : MethodChannel.Result {
                                override fun success(result: Any?) {}

                                override fun error(
                                    errorCode: String,
                                    errorMessage: String?,
                                    errorDetails: Any?,
                                ) {
                                    fallbackAfterInvokeFailure(appContext, cmd, markNotReady = false)
                                }

                                override fun notImplemented() {
                                    fallbackAfterInvokeFailure(appContext, cmd, markNotReady = true)
                                }
                            },
                        )
                } catch (_: Throwable) {
                    fallbackAfterInvokeFailure(appContext, cmd, markNotReady = false)
                }
            }
            return
        }
        launchMainActivityForCmd(appContext, cmd)
    }

    private fun fallbackAfterInvokeFailure(
        appContext: Context,
        cmd: String,
        markNotReady: Boolean,
    ) {
        if (PolyAodHost.hasActiveActivity()) {
            PolyAodHost.requeueWidgetCmd(cmd, markNotReady)
        } else {
            launchMainActivityForCmd(appContext, cmd)
        }
    }

    private fun launchMainActivityForCmd(appContext: Context, cmd: String) {
        try {
            appContext.startActivity(
                Intent(appContext, MainActivity::class.java)
                    .putExtra(MainActivity.EXTRA_WIDGET_CMD, cmd)
                    .putExtra(MainActivity.EXTRA_INTERNAL_NONCE, MainActivity.internalIntentNonce)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            )
        } catch (_: Throwable) {
            PolyAodHost.requeueWidgetCmd(cmd, markNotReady = false)
        }
    }

    companion object {
        const val ACTION_AOD_WIDGET = "com.polyhrom.poly_music.AOD_WIDGET_ACTION"
        const val EXTRA_CMD = "cmd"
        private val ALLOWED_CMDS = setOf("prev", "play_pause", "next", "like")
    }
}
