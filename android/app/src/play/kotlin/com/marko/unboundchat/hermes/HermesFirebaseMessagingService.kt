// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.app.NotificationManager
import android.content.Context
import android.os.Build
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

class HermesFirebaseMessagingService : FirebaseMessagingService() {
    override fun onRegistered(installationId: String) {
        HermesAndroidFcmNative.emit(
            mapOf("type" to "registered", "installation_id" to installationId),
        )
    }

    override fun onUnregistered(installationId: String) {
        HermesAndroidFcmNative.emit(mapOf("type" to "unregistered"))
    }

    override fun onMessageReceived(message: RemoteMessage) {
        // The guard must precede server alerts, queues, keys and preview/Flutter work.
        if (HermesDirectBoot.receive(this) {
                HermesDirectBootPolicy.isMessage(message.data)
            }) return
        if (ServerAlertPush.receive(this, message.data,
                message.priority == RemoteMessage.PRIORITY_HIGH)) {
            HermesWakeDiagnostics.record(this, "server_alert")
            return
        }
        val mailboxWake = HermesE2eWake.parse(message.data)
        if (mailboxWake != null) {
            val state = HermesPreviewScheduler.store(this)
            synchronized(HermesPreviewPolicy.lock) {
                // Classify a denial under the same lock as the existing guard.
                mailboxWake.admit(state.e2eGateways()) { HermesWakeDiagnostics.record(this, it) }
                if (!state.isE2e(mailboxWake.binding)) return
            }
            // Foreground E2E actors reconcile their own signed streams. A neutral
            // wake never borrows the legacy conversation/session authority.
            HermesAndroidFcmNative.queue(this).resync()
            HermesAndroidFcmNative.emit(HermesSignal(HermesSignalKind.RESYNC).platformMap())
            val local = mailboxWake.signal()
            var handled = false
            HermesPreviewScheduler.received(this, local, message.priority == RemoteMessage.PRIORITY_HIGH) {
                handled = true
                showGeneric { HermesGenericNotification(this).show(local) }
            }
            if (!handled) HermesWakeDiagnostics.record(this, "duplicate")
            return
        }
        val signal = HermesSignalParser.parseData(message.data) ?: run {
            HermesWakeDiagnostics.record(this, "payload_invalid")
            return
        }
        val received = HermesAndroidFcmNative.queue(this).receiveResult(signal)
        if (received == HermesSignalReceiveResult.DUPLICATE) {
            HermesWakeDiagnostics.record(this, "duplicate")
            return
        }
        HermesAndroidFcmNative.emit(signal.platformMap())
        // Failed queue persistence must still leave the user a generic alert.
        HermesPreviewScheduler.received(this, signal, message.priority == RemoteMessage.PRIORITY_HIGH) {
            showGeneric { HermesGenericNotification(this).show(signal) }
        }
    }

    private fun showGeneric(post: () -> Unit) {
        if (HermesAppVisibility.isForeground()) {
            HermesWakeDiagnostics.record(this, "app_foreground")
            return
        }
        try {
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val enabled = (Build.VERSION.SDK_INT < Build.VERSION_CODES.N || manager.areNotificationsEnabled()) &&
                (Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                    manager.getNotificationChannel(HermesNotificationChannels.CHANNEL_ID)?.importance != NotificationManager.IMPORTANCE_NONE)
            // Preserve generic publication and preview scheduling even when Android
            // suppresses delivery. A blocked channel must never be called posted.
            post()
            HermesWakeDiagnostics.record(this, if (enabled) "posted" else "channel_disabled")
        } catch (error: RuntimeException) {
            HermesWakeDiagnostics.record(this, "notification_failed")
            throw error
        }
    }

    override fun onDeletedMessages() {
        if (HermesDirectBoot.receive(this)) return
        val queue = HermesAndroidFcmNative.queue(this)
        if (queue.resync()) {
            HermesAndroidFcmNative.emit(
                HermesSignal(HermesSignalKind.RESYNC).platformMap(),
            )
        }
    }

}
