// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import org.junit.Assert.*
import org.junit.Test
import org.json.JSONObject

class HermesE2eWakeTest {
    private val data = mapOf("v" to "1", "binding" to "gw-private", "device" to "ab".repeat(16),
        "epoch" to "1", "cursor" to "42")

    @Test fun `unknown binding is rejected and counted without keeping its identity`() {
        val hint = requireNotNull(HermesE2eWake.parse(data))
        val counters = JSONObject()
        assertFalse(hint.admit(setOf("gw-other")) {
            HermesWakeDiagnostics.record(counters, it, 1234)
        })
        assertFalse(hint.admit(setOf("gw-other")) {
            HermesWakeDiagnostics.record(counters, it, 5678)
        })
        assertEquals(listOf(mapOf("outcome" to "native_wake", "reason" to "binding_unknown",
            "count" to 2L, "timestampMs" to 5678L)), HermesWakeDiagnostics.records(counters))
        assertFalse(counters.toString().contains("gw-private"))
        assertFalse(counters.toString().contains("gw-other"))
    }

    @Test fun `empty context and malformed wake have explicit reasons`() {
        val recorded = mutableListOf<String>()
        val hint = requireNotNull(HermesE2eWake.parse(data))
        assertFalse(hint.admit(emptySet(), recorded::add))
        assertEquals(listOf("context_empty"), recorded)
        for ((key, value) in listOf("v" to "2", "binding" to "bad", "device" to "bad",
            "epoch" to "0", "cursor" to "-1", "epoch" to "01")) {
            recorded.clear()
            assertNull(HermesE2eWake.parse(data + (key to value), recorded::add))
            assertEquals(listOf("payload_invalid"), recorded)
        }
    }

    @Test fun `neutral wake round trip contains no conversation identity`() {
        val hint = requireNotNull(HermesE2eWake.parse(data))
        assertEquals(hint, HermesE2eWake.fromSignal(hint.signal()))
        assertEquals("e2e", hint.signal().channelId)
        assertNull(HermesSignalParser.parseData(data))
        assertNull(HermesE2eWake.parse(data + ("text" to "not allowed")))
        assertNull(HermesE2eWake.fromSignal(hint.signal().copy(e2e = false)))
    }

    @Test fun `private transport marker never reclassifies a legacy tap`() {
        val signal = requireNotNull(HermesE2eWake.parse(data)).signal()
        val extras = signal.dataFields() + (HermesNotificationIntent.MARKER_KEY to HermesE2eWake.INTENT_MARKER)
        val tap = HermesE2eWake.extractTap(HermesNotificationIntent.TRUSTED_ACTIVITY_ALIAS,
            HermesNotificationIntent.ACTION, extras)
        assertTrue(tap?.e2e == true)
        assertNull(HermesNotificationIntent.extract(HermesNotificationIntent.TRUSTED_ACTIVITY_ALIAS,
            HermesNotificationIntent.ACTION, extras))
        val legacy = HermesNotificationIntent.extract(HermesNotificationIntent.TRUSTED_ACTIVITY_ALIAS,
            HermesNotificationIntent.ACTION, extras + (HermesNotificationIntent.MARKER_KEY to "1"))
        assertFalse(legacy!!.e2e)
        assertNull(HermesE2eWake.fromSignal(legacy))
    }

    @Test fun `rejects malformed bindings endpoints epochs and unsafe cursors`() {
        for ((key, value) in listOf("v" to "2", "binding" to "other", "device" to "bad",
            "epoch" to "0", "epoch" to "01", "cursor" to "-1", "cursor" to "01",
            "cursor" to "9007199254740992")) assertNull(HermesE2eWake.parse(data + (key to value)))
        val hint = requireNotNull(HermesE2eWake.parse(data))
        assertNull(HermesE2eWake.fromSignal(hint.signal().copy(cursor = 7)))
    }

    @Test fun `epoch rotation and lower later hints have distinct local identities`() {
        val first = requireNotNull(HermesE2eWake.parse(data)).signal()
        val rotated = requireNotNull(HermesE2eWake.parse(data + mapOf("epoch" to "2", "cursor" to "1"))).signal()
        assertNotEquals(first.eventId, rotated.eventId)
        assertEquals(1L, rotated.cursor)
        assertEquals(2L, HermesE2eWake.fromSignal(rotated)?.epoch)
    }

    @Test fun `swipes remain final without letting high hints block later epochs`() {
        HermesPreviewDelivery.clearDismissedForTest()
        try {
            val first = requireNotNull(HermesE2eWake.parse(data)).signal()
            val rotated = requireNotNull(HermesE2eWake.parse(data + mapOf("epoch" to "2", "cursor" to "1"))).signal()
            val high = requireNotNull(HermesE2eWake.parse(data + mapOf("epoch" to "999", "cursor" to "999999"))).signal()
            HermesPreviewDelivery.markDismissed(first)
            assertTrue(HermesPreviewDelivery.wasDismissed(first))
            assertFalse(HermesPreviewDelivery.wasDismissed(rotated))
            HermesPreviewDelivery.markDismissed(high)
            assertFalse(HermesPreviewDelivery.wasDismissed(rotated))
            HermesPreviewDelivery.markDismissed(rotated)
            HermesPreviewDelivery.markDismissed(first)
            assertTrue(HermesPreviewDelivery.wasDismissed(rotated))
        } finally { HermesPreviewDelivery.clearDismissedForTest() }
    }
}
