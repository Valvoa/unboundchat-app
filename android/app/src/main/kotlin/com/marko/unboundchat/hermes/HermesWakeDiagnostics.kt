// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import org.json.JSONObject

/** One bounded bucket per fixed reason. No payload, binding or account values. */
internal object HermesWakeDiagnostics {
    const val OUTCOME = "native_wake"
    private const val KEY = "native_wake_counts"
    private const val MAX_SAFE = 9_007_199_254_740_991L
    val reasons = setOf(
        "outbox_schedule_failed", "outbox_device_locked", "outbox_worker_started",
        "outbox_engine_failed", "outbox_worker_timed_out", "outbox_worker_ok",
        "outbox_worker_retry", "outbox_worker_interrupted", "payload_invalid",
        "binding_unknown", "context_empty", "app_foreground",
        "tap_persisted", "tap_persistence_failed", "channel_disabled",
        "posted", "duplicate", "server_alert",
        "notification_failed", "direct_boot_received", "direct_boot_posted",
        "direct_boot_cancelled", "direct_boot_failed", "direct_boot_recovery_started",
        "direct_boot_recovery_ok", "direct_boot_recovery_failed", "direct_boot_recovery_timed_out"
    )

    fun record(context: Context, reason: String) = synchronized(HermesPreviewPolicy.lock) {
        val preferences = context.applicationContext.getSharedPreferences(
            HermesPreviewStore.PREFERENCES, Context.MODE_PRIVATE)
        save(preferences, reason)
    }

    fun recordDirectBoot(context: Context, reason: String) = synchronized(HermesPreviewPolicy.lock) {
        save(HermesDirectBoot.preferences(context), reason)
    }

    private fun save(preferences: SharedPreferences, reason: String) {
        val counters = read(preferences)
        record(counters, reason, System.currentTimeMillis())
        val saved = try { preferences.edit().putString(KEY, counters.toString()).commit() }
            catch (error: RuntimeException) {
                Log.w("HermesWake", "wake.counter_store.failed errorType=RuntimeException")
                false
            }
        if (!saved) Log.w("HermesWake", "wake.counter_store.failed")
    }

    fun drain(preferences: SharedPreferences): List<Map<String, Any>> = synchronized(HermesPreviewPolicy.lock) {
        val drained = records(read(preferences))
        val removed = try { preferences.edit().remove(KEY).commit() }
            catch (error: RuntimeException) {
                Log.w("HermesWake", "wake.counter_drain.failed errorType=RuntimeException")
                false
            }
        if (removed) drained else {
            Log.w("HermesWake", "wake.counter_drain.failed")
            emptyList()
        }
    }

    private fun read(preferences: SharedPreferences): JSONObject = try {
        val encoded = preferences.getString(KEY, "{}") ?: "{}"
        if (encoded.length > 4096) {
            Log.w("HermesWake", "wake.counter_read.failed reason=oversize")
            JSONObject()
        } else JSONObject(encoded)
    } catch (error: RuntimeException) {
        Log.w("HermesWake", "wake.counter_read.failed errorType=RuntimeException")
        JSONObject()
    } catch (error: org.json.JSONException) {
        Log.w("HermesWake", "wake.counter_read.failed errorType=JSONException")
        JSONObject()
    }

    fun record(counters: JSONObject, reason: String, now: Long) {
        require(reason in reasons)
        val previous = counters.optJSONObject(reason)?.optLong("count", 0)?.coerceIn(0, MAX_SAFE) ?: 0
        counters.put(reason, JSONObject().put("count", (previous + 1).coerceAtMost(MAX_SAFE))
            .put("timestampMs", now.coerceIn(0, MAX_SAFE)))
    }

    fun records(counters: JSONObject): List<Map<String, Any>> = reasons.mapNotNull { reason ->
        val entry = counters.optJSONObject(reason)
        val count = entry?.optLong("count", 0) ?: 0
        val timestamp = entry?.optLong("timestampMs", -1) ?: -1
        if (count !in 1..MAX_SAFE || timestamp !in 0..MAX_SAFE) null
        else mapOf("outcome" to OUTCOME, "reason" to reason, "count" to count, "timestampMs" to timestamp)
    }
}
