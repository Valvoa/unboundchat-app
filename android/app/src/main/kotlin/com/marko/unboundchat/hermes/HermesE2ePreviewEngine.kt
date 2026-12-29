// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.UserManager
import android.util.Log
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** One read-only Dart engine per job. No Activity, auth refresh or database. */
internal class HermesE2ePreviewEngine(private val context: Context) {
    private val main = Handler(Looper.getMainLooper())
    private var engine: FlutterEngine? = null
    @Volatile private var cancelled = false
    @Volatile var lastOutcome = "network_error"
        private set

    fun cancel() {
        cancelled = true
        main.post { engine?.destroy(); engine = null }
    }

    var recovered: List<HermesRecoveredPreview> = emptyList()
        private set

    fun fetch(job: HermesPreviewJob, account: String?, recovery: Boolean = false): HermesPreview? {
        if (!context.getSystemService(UserManager::class.java).isUserUnlocked) return null
        val done = CountDownLatch(1)
        var preview: HermesPreview? = null
        main.post {
            if (cancelled) { done.countDown(); return@post }
            try {
                val loader = FlutterInjector.instance().flutterLoader()
                loader.startInitialization(context)
                loader.ensureInitializationComplete(context, null)
                val flutter = FlutterEngine(context)
                engine = flutter
                val channel = MethodChannel(flutter.dartExecutor.binaryMessenger,
                    "com.marko.unboundchat/hermes_e2e_preview")
                channel.setMethodCallHandler { call, result ->
                    when (call.method) {
                        "job" -> result.success(mapOf(
                            "account" to account, "gatewayId" to job.signal.gatewayId,
                            "channelId" to job.signal.channelId, "eventId" to job.signal.eventId,
                            "cursor" to job.signal.cursor).toMutableMap().apply {
                                if (recovery) put("recover", true)
                                HermesE2eWake.fromSignal(job.signal)?.let {
                                    put("device", it.device); put("epoch", it.epoch)
                                }
                            })
                        "complete" -> {
                            val complete = decodeHermesPreviewComplete(call.arguments, recovery, job.signal.gatewayId)
                            lastOutcome = complete.outcome
                            preview = complete.preview?.second
                            complete.recovered?.let { recovered = it }
                            result.success(null)
                            done.countDown()
                        }
                        else -> result.notImplemented()
                    }
                }
                flutter.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint(
                    loader.findAppBundlePath(), "hermesE2ePreviewMain"))
            } catch (error: RuntimeException) {
                Log.w("HermesPreview", "preview.engine.failed")
                done.countDown()
            }
        }
        try {
            if (!done.await(25, TimeUnit.SECONDS)) {
                lastOutcome = "timeout"
                Log.w("HermesPreview", "preview.engine.timedOut")
            }
        } catch (error: InterruptedException) {
            Thread.currentThread().interrupt()
            Log.w("HermesPreview", "preview.engine.cancelled")
        } finally { cancel() }
        return preview
    }
}

internal data class HermesPreviewComplete(
    val outcome: String,
    val preview: Pair<HermesSignal, HermesPreview>?,
    val recovered: List<HermesRecoveredPreview>?,
)

internal fun decodeHermesPreviewComplete(
    arguments: Any?,
    recovery: Boolean,
    gatewayId: String?,
): HermesPreviewComplete {
    val reply = arguments as? Map<*, *>
    val reported = reply?.get("outcome") as? String
    var outcome = if (reply?.keys == setOf("outcome", "preview") &&
        reported in setOf("shown", "http_204", "timeout", "network_error")) reported!!
        else "malformed_body"
    val preview = if (outcome == "shown") HermesPreviewPolicy.localPreview(reply?.get("preview")) else null
    var recovered: List<HermesRecoveredPreview>? = null
    if (recovery && outcome in setOf("shown", "http_204")) {
        val resultMap = reply?.get("preview") as? Map<*, *>
        val rows = resultMap?.get("recovered") as? List<*>
        val parsed = rows?.mapNotNull { HermesRecoveredPreview.parse(it, gatewayId) }
        if (rows == null || rows.size > 128 || parsed?.size != rows.size)
            outcome = "malformed_body"
        else recovered = parsed.orEmpty()
    } else if (outcome == "shown" && preview == null) outcome = "malformed_body"
    return HermesPreviewComplete(outcome, preview, recovered)
}
