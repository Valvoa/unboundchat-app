// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.Context
import org.json.JSONObject
import org.unifiedpush.android.connector.PushService
import org.unifiedpush.android.connector.FailedReason
import org.unifiedpush.android.connector.data.PushEndpoint
import org.unifiedpush.android.connector.data.PushMessage

/** Native reception never starts Flutter or relies on an in-memory Dart callback. */
class HermesUnifiedPushService : PushService() {
    override fun onNewEndpoint(endpoint: PushEndpoint, instance: String) = guarded("push_rotate_failed") {
        val keys = endpoint.pubKeySet ?: error("push_keys_missing")
        val credential = JSONObject().put("endpoint", endpoint.url)
            .put("p256dh", keys.pubKey).put("auth", keys.auth).toString()
        if (!HermesUnifiedPushStore(this).endpoint(instance, credential)) return@guarded
        record(this, "push_rotate_ok")
        HermesAndroidFcmNative.emit(mapOf("type" to "unifiedpush", "credential" to credential))
    }
    override fun onMessage(message: PushMessage, instance: String) = guarded("push_receive_failed") {
        synchronized(HermesUnifiedPushStore.lock) {
            if (!HermesUnifiedPushStore(this).accepts(instance)) return@guarded
            if (!message.decrypted || message.content.size !in 1..3993) error("push_message_invalid")
            val json = JSONObject(String(message.content, Charsets.UTF_8))
            val data = json.keys().asSequence().associateWith { json.get(it).toString() }
            if (ServerAlertPush.receive(this, data, false)) return@guarded
            val signal = HermesSignalParser.parseData(data) ?: error("push_message_invalid")
            val received = HermesAndroidFcmNative.queue(this).receiveResult(signal)
            if (received == HermesSignalReceiveResult.DUPLICATE) return@guarded
            if (received == HermesSignalReceiveResult.PERSISTENCE_FAILED) record(this, "push_failed")
            record(this, "push_receive_ok")
            HermesAndroidFcmNative.emit(signal.platformMap())
            // UnifiedPush does not grant FCM's expedited-work exemption.
            HermesPreviewScheduler.received(this, signal, false) {
                if (!HermesAppVisibility.isForeground()) HermesGenericNotification(this).show(signal)
            }
        }
    }
    override fun onUnregistered(instance: String) = guarded("push_unregister_failed") {
        if (HermesUnifiedPushStore(this).unregistered(instance)) {
            record(this, "push_unregister_ok")
            HermesAndroidFcmNative.emit(mapOf("type" to "unifiedpush"))
        }
    }
    override fun onRegistrationFailed(reason: FailedReason, instance: String) = guarded("push_register_failed") {
        if (HermesUnifiedPushStore(this).accepts(instance)) {
            record(this, "push_register_failed")
            HermesAndroidFcmNative.emit(mapOf("type" to "unifiedpush"))
        }
    }
    override fun onTempUnavailable(instance: String) = guarded("push_degraded") {
        if (HermesUnifiedPushStore(this).accepts(instance)) record(this, "push_degraded")
    }
    private fun guarded(failure: String, action: () -> Unit) {
        try { action() } catch (error: Exception) { failed(this, failure, error) }
    }
    companion object {
        fun failed(context: Context, outcome: String, error: Exception) {
            val reason = when (error) {
                is org.json.JSONException -> "native_json_invalid"
                is java.security.GeneralSecurityException -> "native_crypto_unavailable"
                is SecurityException -> "native_permission_refused"
                is IllegalStateException -> "native_state_unavailable"
                else -> "native_push_unavailable"
            }
            record(context, outcome, reason)
        }
        fun record(context: Context, outcome: String, reason: String = "unknown") {
            // Fixed values only, retained for the existing exported-log drain.
            android.util.Log.i("HermesPush", outcome)
            HermesPreviewScheduler.store(context).record(outcome, reason = reason, now = System.currentTimeMillis())
        }
    }
}
