// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build

internal class HermesGenericNotification(private val context: Context) {
    private val applicationInfo get() = context.applicationInfo
    private val packageManager get() = context.packageManager
    private fun getSystemService(name: String) = context.getSystemService(name)
    fun show(signal: HermesSignal, tapSignal: HermesSignal = signal) {
        val manager =
            getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val label = applicationInfo.loadLabel(packageManager)
        val strings = HermesNotificationStrings.preferences(context)
        HermesNotificationChannels.update(context, create = true)
        val text = HermesNotificationStrings.read(
            strings,
            if (signal.eventClass == "needs_input") "needs_input" else "new_message",
        )
        val intent = Intent().apply {
            setClassName(
                context,
                HermesNotificationIntent.TRUSTED_ACTIVITY_ALIAS,
            )
            action = HermesNotificationIntent.ACTION
            // Intent extras do not define PendingIntent identity. A full tag
            // also avoids cross-conversation collisions in the integer hash.
            addCategory(notificationTagFor(signal))
            flags = Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra(HermesNotificationIntent.MARKER_KEY,
                if (tapSignal.e2e) HermesE2eWake.INTENT_MARKER else "1")
            for ((key, value) in tapSignal.dataFields()) putExtra(key, value)
        }
        val pendingIntent = PendingIntent.getActivity(
            context,
            notificationIdFor(signal),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val dismissIntent = Intent(context, HermesNotificationDismissReceiver::class.java).apply {
            action = HermesNotificationDismissReceiver.ACTION
            addCategory(notificationTagFor(signal))
            for ((key, value) in signal.dataFields()) putExtra(key, value)
            if (signal.e2e) putExtra(HermesNotificationIntent.MARKER_KEY, HermesE2eWake.INTENT_MARKER)
        }
        val deleteIntent = PendingIntent.getBroadcast(
            context,
            notificationIdFor(signal),
            dismissIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = notificationBuilder()
            .setSmallIcon(applicationInfo.icon)
            .setContentTitle(label)
            .setContentText(text)
            .setContentIntent(pendingIntent)
            .setDeleteIntent(deleteIntent)
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setGroup(GROUP_KEY)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setOnlyAlertOnce(false)
            .setAutoCancel(true)
            .apply {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    setGroupAlertBehavior(Notification.GROUP_ALERT_CHILDREN)
                }
            }
            .build()
        notification.extras.putString(HermesPreviewNotifier.EVENT_KEY, signal.eventId)
        notification.extras.putLong(HermesPreviewNotifier.CURSOR_KEY, requireNotNull(signal.cursor))
        notification.publicVersion = notification.clone().apply {
            visibility = Notification.VISIBILITY_PUBLIC
        }
        manager.notify(notificationTagFor(signal), notificationIdFor(signal), notification)
        if (manager.areNotificationsEnabled()) HermesDirectBoot.recovered(context)
        val summaryText = HermesNotificationStrings.read(strings, "channel_name")
        // Every update counts against Android's per-package rate; re-posting an
        // unchanged summary on each wake would shed the alerts that matter.
        if (summaryIsCurrent(manager, summaryText)) return
        val summary = notificationBuilder()
            .setSmallIcon(applicationInfo.icon)
            .setContentTitle(label)
            .setContentText(summaryText)
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setGroup(GROUP_KEY)
            .setGroupSummary(true)
            .setOnlyAlertOnce(true)
            .apply {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    setGroupAlertBehavior(Notification.GROUP_ALERT_CHILDREN)
                }
            }
            .build()
        manager.notify(GROUP_KEY, 0, summary)
    }

    private fun summaryIsCurrent(manager: NotificationManager, text: String): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return false
        val active = try { manager.activeNotifications } catch (error: RuntimeException) {
            HermesPreviewScheduler.store(context).record("push_degraded", reason =
                if (error is SecurityException) "native_permission_refused" else "native_push_unavailable",
                now = System.currentTimeMillis())
            return false // Unknown: re-posting the summary is the safe default.
        }
        return active.any {
            it.tag == GROUP_KEY && it.id == 0 &&
                it.notification.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString() == text
        }
    }

    private fun notificationBuilder(): Notification.Builder =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, HermesNotificationChannels.CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }

    private companion object {
        const val GROUP_KEY = "hermes_conversations"
    }
}

