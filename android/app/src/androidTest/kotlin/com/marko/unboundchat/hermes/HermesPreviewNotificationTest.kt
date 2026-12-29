// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import android.os.SystemClock
import io.flutter.util.PathUtils
import java.io.File
import android.test.ServiceTestCase
import com.google.firebase.messaging.RemoteMessage

/** Synthetic content only. Run on an isolated emulator with notification permission. */
@Suppress("DEPRECATION")
class HermesPreviewNotificationTest : ServiceTestCase<HermesFirebaseMessagingService>(HermesFirebaseMessagingService::class.java) {
    private lateinit var signal: HermesSignal
    private lateinit var manager: NotificationManager
    private lateinit var state: HermesPreviewStore

    private fun marker() = File(PathUtils.getDataDirectory(context), "hermes_preview_veto")

    override fun setUp() {
        super.setUp()
        marker().writeText("on\nnone\n")
        setupService()
        val cursor = SystemClock.elapsedRealtimeNanos()
        signal = HermesSignal(HermesSignalKind.WAKE, "unbound_relay_event",
            "fixture-gateway", "fixture-channel", "fixture-event-$cursor", cursor, "final")
        manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        state = HermesPreviewScheduler.store(context)
        assertTrue("Use an isolated emulator with notification permission", manager.areNotificationsEnabled())
        assertTrue(state.clear(null))
        assertTrue(state.setDeviceChoice(false, true))
        assertTrue(state.setEnabled(true))
        HermesAppVisibility.resetForTest()
        HermesNotificationChannels.update(context, create = true)
    }

    override fun tearDown() {
        HermesPreviewNotifier.clearPending()
        manager.cancel(notificationTagFor(signal), notificationIdFor(signal))
        manager.cancel("hermes_conversations", 0)
        state.clear(null)
        HermesPreviewDelivery.clearShown()
        marker().delete()
        super.tearDown()
    }

    fun testBackgroundLocalPreviewReplacesPrivateTextAndKeepsPublicGeneric() {
        checkReplacement(waitForGeneric = true)
    }

    fun testImmediateLocalPreviewAfterGenericPosting() {
        checkReplacement(waitForGeneric = false)
    }

    fun testCurrentEventWaitsForItsGenericInsteadOfReplacingPreviousEvent() {
        service.onMessageReceived(RemoteMessage.Builder("fixture-recipient")
            .setData(signal.dataFields()).build())
        awaitText("New message")
        val previous = signal
        signal = signal.copy(eventId = "fixture-new-${SystemClock.elapsedRealtimeNanos()}", cursor = requireNotNull(signal.cursor) + 1)
        assertFalse(HermesPreviewNotifier(context).exists(signal))
        assertTrue(HermesPreviewNotifier(context).exists(previous))
        service.onMessageReceived(RemoteMessage.Builder("fixture-recipient")
            .setData(signal.dataFields()).build())
        HermesPreviewDelivery.publish(signal, HermesPreview(requireNotNull(signal.eventId), "final",
            "Fixture chat", "Fixture agent", "Current event reply", null), { state.allowsLocal(signal) }, HermesPreviewNotifier(context))
        val shown = awaitText("Current event reply")
        assertEquals(signal.eventId, shown.extras.getString(HermesPreviewNotifier.EVENT_KEY))
        assertEquals(signal.cursor, shown.extras.getLong(HermesPreviewNotifier.CURSOR_KEY))
        assertFalse(HermesPreviewNotifier(context).exists(previous))
        assertEquals(0, HermesPreviewNotifier.pendingCount())
    }

    fun testNoNotificationIsCreatedWhenPendingPreviewExpires() {
        assertTrue(state.receive(signal))
        HermesPreviewDelivery.publish(signal, HermesPreview(requireNotNull(signal.eventId), "final",
            "Fixture chat", "Fixture agent", "Never posted", null), { state.allowsLocal(signal) }, HermesPreviewNotifier(context))
        val deadline = SystemClock.elapsedRealtime() + 2000
        while (HermesPreviewNotifier.pendingCount() > 0 && SystemClock.elapsedRealtime() < deadline) SystemClock.sleep(20)
        assertEquals(0, HermesPreviewNotifier.pendingCount())
        assertFalse(HermesPreviewNotifier(context).exists(signal))
        assertFalse(HermesPreviewDelivery.wasShown(signal))
    }

    private fun checkReplacement(waitForGeneric: Boolean) {
        service.onMessageReceived(RemoteMessage.Builder("fixture-recipient")
            .setData(signal.dataFields()).build())
        if (waitForGeneric) {
            val posted = awaitText("New message")
            assertNotNull(posted.publicVersion)
            assertNull("Original generic snapshot must be acyclic", posted.publicVersion.publicVersion)
            assertNotNull("Swipes must reach the dismissal receiver", posted.deleteIntent)
            assertFalse(HermesPreviewNotifier(context).showsPreview(signal))
        }
        val preview = HermesPreview(requireNotNull(signal.eventId), "final", "Fixture chat", "Fixture agent",
            "Fixture reply", null)
        HermesPreviewDelivery.publish(signal, preview, { state.allowsLocal(signal) },
            HermesPreviewNotifier(context))
        val replaced = awaitText("Fixture reply")
        assertEquals("New message", replaced.publicVersion.extras
            .getCharSequence(Notification.EXTRA_TEXT).toString())
        assertEquals(Notification.VISIBILITY_PRIVATE, replaced.visibility)
        assertNull("Public notification must not contain another public version", replaced.publicVersion.publicVersion)
        // Only an observed marker counts as shown; the public snapshot never carries it.
        assertTrue(HermesPreviewNotifier(context).showsPreview(signal))
        assertNull(replaced.publicVersion.extras.getString(HermesPreviewNotifier.PREVIEW_KEY))
        val notifier = HermesPreviewNotifier(context)
        repeat(3) { index ->
            val next = preview.copy(text = "Fixture revision $index")
            HermesPreviewDelivery.publish(signal, next, { state.allowsLocal(signal) }, notifier)
            val repeated = awaitText(requireNotNull(next.text))
            assertEquals("New message", repeated.publicVersion.extras
                .getCharSequence(Notification.EXTRA_TEXT).toString())
            assertNull(repeated.publicVersion.publicVersion)
        }
        val summary = manager.activeNotifications.single {
            it.tag == "hermes_conversations" && it.id == 0
        }.notification
        assertTrue(summary.flags and Notification.FLAG_GROUP_SUMMARY != 0)
        assertEquals("Hermes messages", summary.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
        assertTrue(HermesPreviewScheduler.privacyChanged(context) { it.setEnabled(false) })
        awaitGone()
        HermesPreviewDelivery.publish(signal, preview, { state.allowsLocal(signal) }, notifier)
        assertTrue(notifier.downgradeAll())
        awaitGone()
        assertTrue(state.setEnabled(true))
        HermesPreviewDelivery.publish(signal, preview, { state.allowsLocal(signal) }, notifier)
        awaitNoPending()
        awaitGone()
    }

    fun testPrivacyRevocationRemovesAlertsEvenDuringRateLimitedUpdateBurst() {
        service.onMessageReceived(RemoteMessage.Builder("fixture-recipient")
            .setData(signal.dataFields()).build())
        val generic = awaitText("New message")
        val private = Notification.Builder.recoverBuilder(context, generic.clone())
            .setContentText("Synthetic private burst").setOnlyAlertOnce(true).build()
        repeat(80) { manager.notify(notificationTagFor(signal), notificationIdFor(signal), private) }
        assertTrue(HermesPreviewScheduler.privacyChanged(context) { it.setEnabled(false) })
        awaitGone()
        assertEquals(0, HermesPreviewNotifier.pendingCount())
    }

    fun testDurableOffCancelsTheJustSubmittedPrivateAlert() {
        service.onMessageReceived(RemoteMessage.Builder("fixture-recipient")
            .setData(signal.dataFields()).build())
        awaitText("New message")
        val notifier = HermesPreviewNotifier(context)
        val preview = HermesPreview(requireNotNull(signal.eventId), "final",
            "Fixture chat", "Fixture agent", "Synthetic private preview", null)
        notifier.replace(signal, preview)
        marker().writeText("off\nnone\n")
        assertTrue(HermesPreviewScheduler.privacyChanged(context) { it.setDeviceChoice(false, false) })
        awaitGone()
        assertFalse(notifier.showsPreview(signal))
    }

    private fun awaitNoPending() {
        val deadline = SystemClock.elapsedRealtime() + 2000
        while (HermesPreviewNotifier.pendingCount() > 0 && SystemClock.elapsedRealtime() < deadline) SystemClock.sleep(20)
        assertEquals(0, HermesPreviewNotifier.pendingCount())
    }

    private fun awaitGone() {
        val deadline = SystemClock.elapsedRealtime() + 3000
        do {
            if (manager.activeNotifications.none { it.tag == notificationTagFor(signal) }) return
            SystemClock.sleep(20)
        } while (SystemClock.elapsedRealtime() < deadline)
        fail("Synthetic private notification remained after privacy revocation")
    }

    private fun awaitText(expected: String): Notification {
        val deadline = SystemClock.elapsedRealtime() + 3000
        do {
            val current = manager.activeNotifications.firstOrNull {
                it.tag == notificationTagFor(signal) && it.id == notificationIdFor(signal)
            }?.notification
            if (current?.extras?.getCharSequence(Notification.EXTRA_TEXT)?.toString() == expected) return current
            SystemClock.sleep(20)
        } while (SystemClock.elapsedRealtime() < deadline)
        fail("Synthetic notification did not reach expected state: $expected")
        throw AssertionError("unreachable")
    }
}
