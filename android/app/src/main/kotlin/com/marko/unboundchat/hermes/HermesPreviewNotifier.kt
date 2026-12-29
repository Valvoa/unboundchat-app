// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock

/** Last application check before sending a private notification to Android. */
internal fun submitHermesPreview(
    exists: () -> Boolean,
    vetoAllows: () -> Boolean,
    notify: () -> Unit,
): Boolean =
    synchronized(HermesPreviewPolicy.lock) {
        if (!exists()) return@synchronized false
        if (!vetoAllows()) return@synchronized false
        notify()
        true
    }

internal class HermesPreviewNotifier(private val context: Context) : HermesPreviewNotifications {
    companion object {
        const val EVENT_KEY = "hermes.preview.event"
        const val CURSOR_KEY = "hermes.preview.cursor"
        /** Set only on a posted preview; the generic public snapshot never carries it. */
        const val PREVIEW_KEY = "hermes.preview.content"
        private var lastPrivateSubmission: Pair<String, Int>? = null
        private val handler by lazy { Handler(Looper.getMainLooper()) }
        private val readiness by lazy { HermesPreviewReadiness(SystemClock::elapsedRealtime,
            { task, delay -> check(handler.postDelayed(task, delay)) }, { handler.removeCallbacks(it) },
            { android.util.Log.w("HermesPreview", "preview.publication.failed") }) }
        private val coalescer by lazy { HermesPreviewCoalescer(SystemClock::elapsedRealtime,
            { task, delay -> check(handler.postDelayed(task, delay)) }, { handler.removeCallbacks(it) },
            { android.util.Log.w("HermesPreview", "preview.coalesce.failed") }) }
        fun cancelPending(signal: HermesSignal) {
            readiness.cancel(notificationTagFor(signal))
            coalescer.cancel(notificationTagFor(signal))
        }
        fun clearPending() {
            readiness.clear()
            coalescer.clear()
        }
        internal fun pendingCount() = readiness.pendingCount + coalescer.pendingCount
    }
    private val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    fun cancelRecoveredWake(signal: HermesSignal) {
        cancelPending(signal)
        if (current(signal) != null && !cancelAlert(notificationTagFor(signal), notificationIdFor(signal)))
            HermesWakeDiagnostics.recordDirectBoot(context, "direct_boot_failed")
    }

    override fun isForeground() = HermesAppVisibility.isForeground()
    private fun current(signal: HermesSignal) = manager.activeNotifications.firstOrNull {
        it.tag == notificationTagFor(signal) && it.id == notificationIdFor(signal) &&
            it.notification.extras.getString(EVENT_KEY) == signal.eventId &&
            it.notification.extras.getLong(CURSOR_KEY, -1L) == signal.cursor
    }
    override fun exists(signal: HermesSignal) = current(signal) != null
    // notify() has no acceptance result; only the posted marker proves the update landed.
    override fun showsPreview(signal: HermesSignal) =
        current(signal)?.notification?.extras?.getString(PREVIEW_KEY) == signal.eventId
    override fun throttle(signal: HermesSignal, release: () -> Unit, settled: () -> Unit) =
        coalescer.submit(notificationTagFor(signal), settled, release)
    override fun whenReady(signal: HermesSignal, allowed: () -> Boolean, ready: () -> Unit, settled: () -> Unit): () -> Unit {
        val state = HermesPreviewScheduler.store(context)
        val generation = state.localGeneration(signal)
        return readiness.await(notificationTagFor(signal),
            { allowed() && state.allowsLocal(signal, generation) && !isForeground() },
            { exists(signal) }, ready, settled)
    }
    override fun replace(signal: HermesSignal, preview: HermesPreview) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
        val old = current(signal)?.notification ?: return
        val generic = old.publicVersion ?: old
        val strings = HermesNotificationStrings.preferences(context)
        val genericTitle = generic.extras.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val genericText = generic.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString().orEmpty()
        val text = HermesPreviewPolicy.sanitize(preview.text ?: preview.mediaKind?.let {
            // Only labels supplied by the translated foreground bridge may be shown.
            strings.getString("media_$it", null)
        } ?: genericText, 160, genericText)
        // recoverBuilder owns and mutates its input. Keep the public snapshot
        // separate: using it as both builder input and publicVersion creates a
        // self-reference inside Android's setPublicVersion clone operation.
        val notification = Notification.Builder.recoverBuilder(context, generic.clone())
            .setContentTitle(HermesPreviewPolicy.sanitize(preview.title, 80, genericTitle))
            .setSubText(HermesPreviewPolicy.sanitize(preview.sender, 40, ""))
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(generic)
            .addExtras(Bundle().apply { putString(PREVIEW_KEY, signal.eventId) })
            .build()
        postIfPresent(signal) {
            if (isForeground() || !HermesPreviewScheduler.store(context).allowsLocal(signal)) return@postIfPresent
            val tag = notificationTagFor(signal)
            val id = notificationIdFor(signal)
            val state = HermesPreviewScheduler.store(context)
            val submitted = submitHermesPreview({ exists(signal) }, state::vetoAllows) {
                manager.notify(tag, id, notification)
                lastPrivateSubmission = tag to id
            }
            if (!submitted) return@postIfPresent
            try {
                if (showsPreview(signal)) HermesPreviewScheduler.store(context).record("shown", now = System.currentTimeMillis())
            } catch (error: RuntimeException) {
                HermesPreviewScheduler.store(context).record("publication_pending", now = System.currentTimeMillis())
            }
        }
    }

    /**
     * The user swiped this event's alert away. Android cannot make the active
     * check and notify() atomic, so an update racing the swipe may already have
     * re-posted it; that copy is removed here and later updates are refused.
     */
    fun dismissed(signal: HermesSignal) = synchronized(HermesPreviewPolicy.lock) {
        HermesPreviewDelivery.markDismissed(signal)
        HermesPreviewScheduler.store(context).record("dismissed", now = System.currentTimeMillis())
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return@synchronized
        val resurrected = try { exists(signal) } catch (error: RuntimeException) {
            android.util.Log.w("HermesPreview", "preview.dismiss_snapshot.failed")
            return@synchronized
        }
        if (resurrected) cancelAlert(notificationTagFor(signal), notificationIdFor(signal))
    }

    /** Revocation must remove private alerts even when Android sheds notify updates. */
    fun downgradeAll(): Boolean = synchronized(HermesPreviewPolicy.lock) {
        clearPending()
        HermesPreviewDelivery.clearShown()
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return@synchronized true
        var cleared = true
        val recent = lastPrivateSubmission
        if (recent != null) {
            cleared = cancelAlert(recent.first, recent.second)
            if (cleared) lastPrivateSubmission = null
        }
        val active = try { manager.activeNotifications } catch (error: RuntimeException) {
            android.util.Log.w("HermesPreview", "preview.cancel_snapshot.failed")
            return@synchronized false
        }
        for (notification in active) {
            if (notification.tag?.startsWith("hermes:") != true) continue
            if (recent != null && recent.first == notification.tag && recent.second == notification.id && cleared) continue
            if (!cancelAlert(notification.tag, notification.id)) cleared = false
        }
        if (!cancelAlert("hermes_conversations", 0)) cleared = false
        cleared
    }

    /** E2E context changes cannot cancel another gateway's legacy notification. */
    fun downgradeGateways(gateways: Set<String>): Boolean {
        val prefixes = gateways.map { "hermes:${it.length}:$it" }
        val active = try { manager.activeNotifications } catch (error: RuntimeException) {
            android.util.Log.w("HermesPreview", "preview.cancel_snapshot.failed")
            return false
        }
        var cleared = true
        for (notification in active) {
            val tag = notification.tag ?: continue
            if (prefixes.none { tag.startsWith(it) }) continue
            readiness.cancel(tag)
            coalescer.cancel(tag)
            if (!cancelAlert(tag, notification.id)) cleared = false
        }
        return cleared
    }

    private fun cancelAlert(tag: String, id: Int): Boolean {
        repeat(2) {
            try {
                manager.cancel(tag, id)
                return true
            } catch (error: RuntimeException) {
                android.util.Log.w("HermesPreview", "preview.cancel.failed")
            }
        }
        return false
    }
}
