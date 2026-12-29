// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import org.junit.Assert.*
import org.junit.Test

class HermesDirectBootPolicyTest {
    @Test fun `only strict reply wake shapes qualify for a locked new-message alert`() {
        assertTrue(HermesDirectBootPolicy.isMessage(mapOf("v" to "1", "binding" to "gw-private",
            "device" to "ab".repeat(16), "epoch" to "1", "cursor" to "42")))
        assertFalse(HermesDirectBootPolicy.isMessage(mapOf("binding" to "gw-private",
            "event" to "server_offline", "time" to "1")))
        assertFalse(HermesDirectBootPolicy.isMessage(mapOf("text" to "PRIVATE_CONTENT")))
    }

    @Test fun `recovered candidates keep real chat identity and match late neutral wakes exactly`() {
        val row = mapOf("gatewayId" to "gw-private", "channelId" to "chat", "eventId" to "event",
            "eventClass" to "final", "title" to "Agent", "sender" to "Hermes", "text" to "PRIVATE_CONTENT",
            "device" to "ab".repeat(16), "epoch" to 2L, "cursor" to 42L)
        val result = requireNotNull(HermesRecoveredPreview.parse(row, "gw-private"))
        assertEquals("chat", result.signal.channelId)
        assertEquals("event", result.signal.eventId)
        assertEquals("e2e:${"ab".repeat(16)}:2:42", result.wake.eventId)
        assertEquals(result.signal.cursor, result.wake.cursor)
        val extras = result.wake.dataFields() + (HermesNotificationIntent.MARKER_KEY to HermesE2eWake.INTENT_MARKER)
        assertNotNull(HermesE2eWake.extractTap(HermesNotificationIntent.TRUSTED_ACTIVITY_ALIAS,
            HermesNotificationIntent.ACTION, extras))
        assertNull(HermesRecoveredPreview.parse(row, "gw-other"))
        for ((key, value) in listOf("cursor" to 1.5, "epoch" to "2", "cursor" to 0,
                "device" to "bad", "extra" to "PRIVATE_CONTENT"))
            assertNull(HermesRecoveredPreview.parse(row + (key to value), "gw-private"))
    }

    @Test fun `timeouts retain their unknown outcome rather than being counted as failures`() {
        assertEquals("direct_boot_recovery_timed_out", HermesDirectBootPolicy.recoveryReason("timeout"))
        assertEquals("direct_boot_recovery_failed", HermesDirectBootPolicy.recoveryReason("network_error"))
    }

    private class Port : HermesDirectBootPolicy.Port {
        var isUnlocked = false
        var hasPending = false
        var notifications = true
        var alerts = 0
        var recoveries = 0
        var cancellations = 0
        var listeners = 0
        var fail = ""
        var unlockOnPost = false
        var unlockOnSettings = false
        val events = mutableListOf<String>()
        override fun unlocked() = isUnlocked
        override fun pending() = hasPending
        override fun pending(value: Boolean) { check(fail != "save"); hasPending = value }
        override fun observeUnlock() { listeners++ }
        override fun enabled(): Boolean { if (unlockOnSettings) isUnlocked = true; return notifications }
        override fun post() { check(fail != "post"); alerts = 1; if (unlockOnPost) isUnlocked = true }
        override fun cancel() { check(fail != "cancel"); cancellations++; alerts = 0 }
        override fun recover() { check(fail != "recover"); recoveries++ }
        override fun record(reason: String) { events.add(reason) }
    }

    @Test fun `locked wake is consumed without invoking normal recovery and repeated wakes leave one alert`() {
        val port = Port(); val policy = HermesDirectBootPolicy(port)
        repeat(3) { assertTrue(policy.receive()) }
        assertEquals(1, port.alerts)
        assertTrue(port.hasPending)
        assertEquals(0, port.recoveries)
        assertEquals(3, port.listeners)
        assertEquals(3, port.events.count { it == "direct_boot_received" })
        assertEquals(3, port.events.count { it == "direct_boot_posted" })
    }

    @Test fun `disabled app or channel never posts but still catches up on unlock`() {
        val port = Port().apply { notifications = false }; val policy = HermesDirectBootPolicy(port)
        assertTrue(policy.receive())
        assertEquals(0, port.alerts)
        assertEquals(listOf("direct_boot_received", "channel_disabled"), port.events)
        port.isUnlocked = true
        policy.afterUnlock()
        assertEquals(1, port.recoveries)
        policy.recovered()
        assertFalse(port.hasPending)
    }

    @Test fun `unlocked wakes continue through the normal path without a generic boot alert`() {
        val port = Port().apply { isUnlocked = true }; val policy = HermesDirectBootPolicy(port)
        assertFalse(policy.receive())
        assertEquals(0, port.alerts)
        assertEquals(0, port.recoveries)
        assertTrue(port.events.isEmpty())
    }

    @Test fun `unlock schedules catchup and cancellation waits for real publication or empty catchup`() {
        val port = Port(); val policy = HermesDirectBootPolicy(port)
        policy.receive()
        policy.afterUnlock()
        policy.recovered()
        assertEquals(0, port.recoveries)
        assertEquals(0, port.cancellations)
        port.isUnlocked = true
        policy.afterUnlock()
        assertEquals(1, port.recoveries)
        assertEquals(1, port.alerts)
        policy.recovered()
        policy.recovered()
        assertEquals(0, port.alerts)
        assertEquals(1, port.cancellations)
        assertEquals(1, port.events.count { it == "direct_boot_cancelled" })
    }

    @Test fun `unlock racing a disabled channel still schedules catchup`() {
        val port = Port().apply { notifications = false; unlockOnSettings = true }
        assertTrue(HermesDirectBootPolicy(port).receive())
        assertEquals(1, port.recoveries)
        assertEquals(0, port.alerts)
    }

    @Test fun `unlock racing notification publication still schedules catchup`() {
        val port = Port().apply { unlockOnPost = true }; val policy = HermesDirectBootPolicy(port)
        assertTrue(policy.receive())
        assertEquals(1, port.recoveries)
        policy.recovered()
        assertEquals(0, port.alerts)
    }

    @Test fun `locked failures never fall through to credential storage and are counted`() {
        for (failure in listOf("post", "save")) {
            val port = Port().apply { fail = failure }
            assertTrue(HermesDirectBootPolicy(port).receive())
            assertTrue(port.events.contains("direct_boot_failed"))
            assertEquals(0, port.recoveries)
        }
    }

    @Test fun `failed catchup admission and cancellation retain the retry flag and emit diagnostics`() {
        for (failure in listOf("recover", "cancel")) {
            val port = Port(); val policy = HermesDirectBootPolicy(port)
            policy.receive(); port.isUnlocked = true; port.fail = failure
            if (failure == "recover") policy.afterUnlock() else policy.recovered()
            assertTrue(port.hasPending)
            assertTrue(port.events.contains("direct_boot_failed"))
            port.fail = ""
            policy.afterUnlock(); policy.recovered()
            assertFalse(port.hasPending)
        }
    }
}
