// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.UserManager
import androidx.work.Data
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequest
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Both push flavors use the same durable, content-free background hand-off. */
internal object ServerAlertPush {
    fun receive(context: Context, data: Map<String, String>, highPriority: Boolean): Boolean {
        if (data["kind"] != "server_alert" && data["event"] !in
            setOf("server_offline", "server_recovered", "server_outage_summary")) return false
        ServerAlertOutcomes.record(context, "received")
        val expected = setOf("binding", "event", "time") +
            if (data.containsKey("kind")) setOf("kind") else emptySet()
        val time = data["time"]?.takeIf { it.matches(Regex("^(0|[1-9][0-9]{0,15})$")) }?.toLongOrNull()
        if (data.keys != expected || data["kind"]?.let { it != "server_alert" } == true ||
            data["binding"]?.matches(Regex("^gw-[A-Za-z0-9_-]{1,80}$")) != true ||
            data["event"] !in setOf("server_offline", "server_recovered", "server_outage_summary") ||
            time == null || time > 9007199254740991L) {
            ServerAlertOutcomes.record(context, "suppressed", "invalid_payload")
            return true
        }
        try {
            val input = Data.Builder()
            for ((key, value) in data) input.putString(key, value)
            val work = OneTimeWorkRequest.Builder(ServerAlertWorker::class.java).setInputData(input.build())
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && highPriority) {
                work.setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
            }
            // One engine owns local alert display at a time, in receive order.
            WorkManager.getInstance(context).enqueueUniqueWork("server-alert-delivery",
                ExistingWorkPolicy.APPEND_OR_REPLACE, work.build())
        } catch (error: Exception) {
            ServerAlertOutcomes.record(context, "failed", "schedule_unavailable")
        }
        return true
    }
}

/** Fixed codes only. Dart drains these into the exported app log on resume. */
internal object ServerAlertOutcomes {
    private val lock = Any()
    private fun preferences(context: Context) =
        context.getSharedPreferences("server_alert_outcomes", Context.MODE_PRIVATE)
    fun record(context: Context, outcome: String, reason: String = "none") = synchronized(lock) {
        android.util.Log.i("ServerAlert", "server_alert.$outcome reason=$reason")
        try {
            val preferences = preferences(context)
            val rows = JSONArray(preferences.getString("outcomes", "[]"))
            rows.put(JSONObject().put("outcome", outcome).put("reason", reason)
                .put("timestampMs", System.currentTimeMillis()))
            while (rows.length() > 32) rows.remove(0)
            if (!preferences.edit().putString("outcomes", rows.toString()).commit()) {
                android.util.Log.w("ServerAlert", "server_alert.failed reason=diagnostics_unavailable")
            }
        } catch (error: Exception) {
            android.util.Log.w("ServerAlert", "server_alert.failed reason=diagnostics_unavailable")
        }
    }
    fun drain(context: Context): List<Map<String, Any>> = synchronized(lock) {
        try {
            val preferences = preferences(context)
            val rows = JSONArray(preferences.getString("outcomes", "[]"))
            val result = (0 until rows.length()).map { index ->
                val row = rows.getJSONObject(index)
                mapOf("outcome" to row.getString("outcome"), "reason" to row.getString("reason"),
                    "timestampMs" to row.getLong("timestampMs"))
            }
            if (preferences.edit().remove("outcomes").commit()) result else emptyList()
        } catch (error: Exception) {
            android.util.Log.w("ServerAlert", "server_alert.failed reason=diagnostics_unavailable")
            emptyList()
        }
    }
}

class ServerAlertWorker(context: Context, parameters: WorkerParameters) : Worker(context, parameters) {
    private val main = Handler(Looper.getMainLooper())
    private var engine: FlutterEngine? = null
    @Volatile private var cancelled = false

    override fun doWork(): Result {
        if (!applicationContext.getSystemService(UserManager::class.java).isUserUnlocked) {
            ServerAlertOutcomes.record(applicationContext, "suppressed", "device_locked")
            return Result.success()
        }
        val done = CountDownLatch(1)
        main.post {
            if (cancelled) { done.countDown(); return@post }
            try {
                val loader = FlutterInjector.instance().flutterLoader()
                loader.startInitialization(applicationContext)
                loader.ensureInitializationComplete(applicationContext, null)
                val flutter = FlutterEngine(applicationContext)
                engine = flutter
                MethodChannel(flutter.dartExecutor.binaryMessenger,
                    "com.marko.unboundchat/server_alert").setMethodCallHandler { call, result ->
                    when (call.method) {
                        "job" -> result.success(inputData.keyValueMap)
                        "complete" -> {
                            val reply = call.arguments as? Map<*, *>
                            val value = reply?.get("outcome")
                            val outcome = if (value in setOf("shown", "suppressed", "failed", "timedOut")) value as String else "failed"
                            val rawReason = reply?.get("reason")
                            val reason = if (rawReason in setOf("none", "local_policy", "not_registered",
                                "owner_changed", "duplicate", "timed_out", "display_unavailable",
                                "invalid_payload", "engine_unavailable")) rawReason as String else "local_policy"
                            ServerAlertOutcomes.record(applicationContext, outcome, reason)
                            result.success(null)
                            done.countDown()
                        }
                        else -> result.notImplemented()
                    }
                }
                flutter.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint(
                    loader.findAppBundlePath(),
                    "package:unboundchat/services/notifications/server_alert_background.dart",
                    "serverAlertBackgroundMain"))
            } catch (error: Exception) {
                ServerAlertOutcomes.record(applicationContext, "failed", "engine_unavailable")
                done.countDown()
            }
        }
        try {
            if (!done.await(20, TimeUnit.SECONDS)) {
                ServerAlertOutcomes.record(applicationContext, "timedOut", "engine_timeout")
            }
        } catch (error: InterruptedException) {
            Thread.currentThread().interrupt()
            ServerAlertOutcomes.record(applicationContext, "suppressed", "worker_stopped")
        } finally { onStopped() }
        return Result.success()
    }

    override fun onStopped() {
        cancelled = true
        main.post { engine?.destroy(); engine = null }
    }
}
