// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.SharedPreferences
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HermesSignalTest {
    @Test
    fun `native capture persists navigation before clearing and emitting`() {
        val signal = HermesE2eWake("gw-agent", "ab".repeat(16), 3, 42).signal().copy(kind = HermesSignalKind.TAP)
        val storage = MemorySignalStorage()
        val queue = HermesSignalQueue(storage)
        val order = mutableListOf<String>()
        storage.rejectSaves = true
        assertFalse(HermesNotificationTapCapture.capture(signal, queue, order::add,
            { error("must not emit an unsaved tap") }, { error("must retain marker") }))
        assertEquals(listOf("tap_persistence_failed"), order)
        assertTrue(queue.pending().isEmpty())
        storage.rejectSaves = false
        storage.throwOnSave = true
        order.clear()
        assertFalse(HermesNotificationTapCapture.capture(signal, queue, order::add,
            { error("must not emit after storage exception") }, { error("must retain marker") }))
        assertEquals(listOf("tap_persistence_failed"), order)
        storage.throwOnSave = false
        order.clear()
        assertTrue(HermesNotificationTapCapture.capture(signal, queue, order::add, {
            assertEquals(signal, HermesSignalParser.parsePlatformMap(it))
            order.add("emit")
        }, {
            assertEquals(listOf(signal), HermesSignalQueue(storage).pending())
            order.add("clear")
        }))
        assertEquals(listOf("tap_persisted", "clear", "emit"), order)
        assertEquals(listOf(signal), queue.pending())
    }

    @Test
    fun `E2E tap survives durable queue recreation and ACK`() {
        val wake = HermesE2eWake("gw-agent", "ab".repeat(16), 3, 42)
        val tap = requireNotNull(HermesE2eWake.extractTap(
            HermesNotificationIntent.TRUSTED_ACTIVITY_ALIAS, HermesNotificationIntent.ACTION,
            wake.signal().dataFields() + (HermesNotificationIntent.MARKER_KEY to HermesE2eWake.INTENT_MARKER)))
        val preferences = MemorySharedPreferences()
        val queue = HermesSignalQueue(SharedPreferencesSignalStorage(preferences))
        assertTrue(queue.tapped(tap))
        val rebuilt = HermesSignalQueue(SharedPreferencesSignalStorage(preferences))
        val restored = rebuilt.pending().single()
        assertTrue(restored.e2e)
        assertEquals(HermesSignalKind.TAP, restored.kind)
        assertEquals(wake, HermesE2eWake.fromSignal(restored))
        val ack = requireNotNull(HermesSignalParser.parsePlatformMap(restored.platformMap()))
        assertEquals(HermesSignalAcknowledgeResult.ACKNOWLEDGED, rebuilt.acknowledge(ack))
        assertTrue(HermesSignalQueue(SharedPreferencesSignalStorage(preferences)).pending().isEmpty())
    }

    @Test
    fun `failed wake persistence differs from duplicate`() {
        val storage = MemorySignalStorage()
        val queue = HermesSignalQueue(storage)
        val signal = HermesSignalParser.parseData(wakeData())!!
        storage.rejectSaves = true
        assertEquals(HermesSignalReceiveResult.PERSISTENCE_FAILED, queue.receiveResult(signal))
        storage.rejectSaves = false
        assertEquals(HermesSignalReceiveResult.SAVED, queue.receiveResult(signal))
        assertEquals(HermesSignalReceiveResult.DUPLICATE, queue.receiveResult(signal))
    }

    @Test
    fun `parser accepts only the two optional event classes`() {
        for (eventClass in listOf("final", "needs_input")) {
            val data = wakeData() + ("event_class" to eventClass)
            assertEquals(data, HermesSignalParser.parseData(data)?.dataFields())
        }
        assertNull(HermesSignalParser.parseData(wakeData() + ("event_class" to "other")))
        assertNull(HermesSignalParser.parseData(
            wakeData() + mapOf("event_class" to "final", "extra" to "x"),
        ))
        assertNull(HermesSignalParser.parseData(
            (wakeData() - "cursor") + ("event_class" to "final"),
        ))
    }

    @Test
    fun `notification id belongs to the conversation`() {
        val signal = HermesSignalParser.parseData(wakeData())!!
        assertEquals(notificationIdFor(signal), notificationIdFor(signal.copy(eventId = "event-2", cursor = 8)))
        assertFalse(notificationIdFor(signal) == notificationIdFor(signal.copy(channelId = "channel-2")))
        assertFalse(notificationIdFor(signal) == notificationIdFor(signal.copy(gatewayId = "gateway-2")))
    }

    @Test
    fun `payload parser accepts exactly the generic contract`() {
        val signal = HermesSignalParser.parseData(wakeData())

        assertEquals(HermesSignalKind.WAKE, signal?.kind)
        assertEquals(7L, signal?.cursor)
        assertNull(signal?.eventClass)
        assertEquals(wakeData(), signal?.dataFields())
    }

    @Test
    fun `payload parser rejects malformed and content carrying data`() {
        assertNull(HermesSignalParser.parseData(wakeData() - "cursor"))
        assertNull(HermesSignalParser.parseData(wakeData() + ("cursor" to "-1")))
        assertNull(HermesSignalParser.parseData(wakeData() + ("cursor" to "9007199254740992")))
        assertNull(HermesSignalParser.parseData(wakeData() + ("body" to "private")))
        assertNull(HermesSignalParser.parseData(wakeData() + ("prompt" to "private")))
        assertNull(HermesSignalParser.parseData(wakeData() + ("extra" to "private")))
        assertNull(
            HermesSignalParser.parseData(
                wakeData() + ("gateway_id" to "x".repeat(201)),
            ),
        )
    }

    @Test
    fun `bounded queue deduplicates and supports wake tap resync and ACK`() {
        val storage = MemorySignalStorage()
        val queue = HermesSignalQueue(storage, maximumSize = 2)
        val first = HermesSignalParser.parseData(wakeData())!!
        val second = HermesSignalParser.parseData(
            wakeData().mapValues { (key, value) -> if (key == "event_id") "event-2" else value },
        )!!
        val third = HermesSignalParser.parseData(
            wakeData().mapValues { (key, value) -> if (key == "event_id") "event-3" else value },
        )!!

        queue.received(first)
        queue.received(first)
        queue.received(second)
        queue.received(third)
        assertEquals(listOf("event-2", "event-3"), queue.pending().map { it.eventId })

        queue.tapped(third)
        assertEquals(HermesSignalKind.TAP, queue.pending().last().kind)
        assertEquals(
            HermesSignalKind.TAP,
            HermesSignalQueue(storage, 2).pending().last().kind,
        )
        queue.resync()
        assertEquals(listOf(HermesSignalKind.TAP, HermesSignalKind.RESYNC), queue.pending().map { it.kind })

        queue.acknowledge(queue.pending().last())
        assertEquals(listOf(HermesSignalKind.TAP), queue.pending().map { it.kind })
        assertEquals(queue.pending(), storage.load())

        queue.acknowledge(queue.pending().single())
        queue.tapped(first)
        assertEquals(listOf(HermesSignalKind.TAP), queue.pending().map { it.kind })
        assertEquals("event-1", queue.pending().single().eventId)
    }

    @Test
    fun `cold start tap keeps only the five generic fields`() {
        val extras = wakeData() + mapOf(
            HermesNotificationIntent.MARKER_KEY to "1",
            "google.message_id" to "transport-id",
            "collapse_key" to "transport-collapse",
        )

        val signal = HermesNotificationIntent.extract(
            HermesNotificationIntent.TRUSTED_ACTIVITY_ALIAS,
            HermesNotificationIntent.ACTION,
            extras,
        )

        assertEquals(HermesSignalKind.TAP, signal?.kind)
        assertEquals(wakeData(), signal?.dataFields())
        assertNull(
            HermesNotificationIntent.extract(
                "com.marko.unboundchat.MainActivity",
                HermesNotificationIntent.ACTION,
                extras,
            ),
        )
    }

    @Test
    fun `ACK distinguishes an absent signal from failed durable removal`() {
        val storage = MemorySignalStorage()
        val queue = HermesSignalQueue(storage)
        val signal = HermesSignalParser.parseData(wakeData())!!
        queue.received(signal)

        storage.rejectSaves = true
        assertEquals(
            HermesSignalAcknowledgeResult.PERSISTENCE_FAILED,
            queue.acknowledge(signal),
        )
        assertEquals(listOf(signal), queue.pending())

        storage.rejectSaves = false
        assertEquals(
            HermesSignalAcknowledgeResult.ACKNOWLEDGED,
            queue.acknowledge(signal),
        )
        assertEquals(
            HermesSignalAcknowledgeResult.ALREADY_ABSENT,
            queue.acknowledge(signal),
        )
    }

    @Test
    fun `serialized queue survives process recreation through shared preferences`() {
        val preferences = MemorySharedPreferences()
        val signal = HermesSignalParser.parseData(wakeData())!!
        var queue = HermesSignalQueue(SharedPreferencesSignalStorage(preferences))
        assertTrue(queue.received(signal))
        assertTrue(queue.tapped(signal))

        queue = HermesSignalQueue(SharedPreferencesSignalStorage(preferences))
        val restored = queue.pending().single()
        assertEquals(HermesSignalKind.TAP, restored.kind)
        assertEquals(signal.eventKey(), restored.eventKey())
        assertEquals(
            HermesSignalAcknowledgeResult.ACKNOWLEDGED,
            queue.acknowledge(restored),
        )

        queue = HermesSignalQueue(SharedPreferencesSignalStorage(preferences))
        assertTrue(queue.pending().isEmpty())
    }

    @Test
    fun `foreground visibility is reference counted`() {
        HermesAppVisibility.resetForTest()
        assertFalse(HermesAppVisibility.isForeground())
        HermesAppVisibility.onActivityStarted()
        HermesAppVisibility.onActivityStarted()
        HermesAppVisibility.onActivityStopped()
        assertTrue(HermesAppVisibility.isForeground())
        HermesAppVisibility.onActivityStopped()
        assertFalse(HermesAppVisibility.isForeground())
    }

    @Test
    fun `old persisted queue loads without a class`() {
        val preferences = MemorySharedPreferences()
        preferences.edit().putString("queue", """
            [{"type":"wake","event_type":"unbound_relay_event","gateway_id":"gateway-1",
              "channel_id":"channel-1","event_id":"event-1","cursor":"7"}]
        """.trimIndent()).commit()
        val queue = HermesSignalQueue(SharedPreferencesSignalStorage(preferences))
        assertEquals(HermesSignalParser.parseData(wakeData()), queue.pending().single())
        assertNull(queue.pending().single().eventClass)
    }

    @Test
    fun `class survives storage and tap but stays out of Dart maps and ACK`() {
        val preferences = MemorySharedPreferences()
        val data = wakeData() + ("event_class" to "needs_input")
        val signal = HermesSignalParser.parseData(data)!!
        var queue = HermesSignalQueue(SharedPreferencesSignalStorage(preferences))
        assertTrue(queue.received(signal))
        assertFalse(queue.received(signal))
        queue = HermesSignalQueue(SharedPreferencesSignalStorage(preferences))
        assertEquals("needs_input", queue.pending().single().eventClass)
        assertEquals(wakeData() + ("type" to "wake"), signal.platformMap())
        val legacyAck = HermesSignalParser.parsePlatformMap(signal.platformMap())!!
        assertEquals(HermesSignalAcknowledgeResult.ACKNOWLEDGED, queue.acknowledge(legacyAck))
        assertTrue(queue.pending().isEmpty())

        val tap = HermesNotificationIntent.extract(
            HermesNotificationIntent.TRUSTED_ACTIVITY_ALIAS,
            HermesNotificationIntent.ACTION,
            data + (HermesNotificationIntent.MARKER_KEY to "1"),
        )!!
        assertEquals("needs_input", tap.eventClass)
        assertTrue(queue.tapped(tap))
        assertEquals(HermesSignalAcknowledgeResult.ALREADY_ABSENT, queue.acknowledge(legacyAck))
        queue = HermesSignalQueue(SharedPreferencesSignalStorage(preferences))
        assertEquals(tap, queue.pending().single())
        assertEquals(
            HermesSignalAcknowledgeResult.ACKNOWLEDGED,
            queue.acknowledge(HermesSignalParser.parsePlatformMap(tap.platformMap())!!),
        )
    }

    @Test
    fun `notification strings fall back and accept only a complete bounded map`() {
        val preferences = MemorySharedPreferences()
        val defaults = mapOf(
            "new_message" to "New message",
            "needs_input" to "Needs your input",
            "channel_name" to "Hermes messages",
            "channel_description" to "Messages from your Hermes agents",
        )
        for ((key, value) in defaults) {
            assertEquals(value, HermesNotificationStrings.read(preferences, key))
        }
        val translated = defaults + ("new_message" to "Nova poruka")
        assertTrue(HermesNotificationStrings.store(preferences, translated))
        assertEquals("Nova poruka", HermesNotificationStrings.read(preferences, "new_message"))
        assertNull(HermesNotificationStrings.validate(defaults + ("extra" to "x")))
        assertNull(HermesNotificationStrings.validate(defaults - "channel_name"))
        assertNull(HermesNotificationStrings.validate(defaults + ("new_message" to "x".repeat(121))))
        assertNull(HermesNotificationStrings.validate(defaults + ("new_message" to 42)))
        assertNull(HermesNotificationStrings.validate(defaults + ("new_message" to " ")))
        assertEquals(
            "x".repeat(120),
            HermesNotificationStrings.validate(defaults + ("new_message" to "x".repeat(120)))?.get("new_message"),
        )
        assertFalse(HermesNotificationStrings.store(preferences, defaults + ("extra" to "x")))
        assertEquals("Nova poruka", HermesNotificationStrings.read(preferences, "new_message"))
    }

    private fun wakeData() = mapOf(
        "event_type" to "unbound_relay_event",
        "gateway_id" to "gateway-1",
        "channel_id" to "channel-1",
        "event_id" to "event-1",
        "cursor" to "7",
    )
}

private class MemorySignalStorage : HermesSignalStorage {
    private var signals = emptyList<HermesSignal>()
    var rejectSaves = false
    var throwOnSave = false

    override fun load(): List<HermesSignal> = signals

    override fun save(signals: List<HermesSignal>): Boolean {
        if (throwOnSave) throw IllegalStateException("storage unavailable")
        if (rejectSaves) return false
        this.signals = signals.toList()
        return true
    }
}

private class MemorySharedPreferences : SharedPreferences {
    private val values = mutableMapOf<String, Any?>()
    private val listeners = mutableSetOf<SharedPreferences.OnSharedPreferenceChangeListener>()

    override fun getAll(): MutableMap<String, *> = values.toMutableMap()

    override fun getString(key: String?, defaultValue: String?): String? =
        values[key] as? String ?: defaultValue

    override fun getStringSet(key: String?, defaultValues: MutableSet<String>?): MutableSet<String>? =
        @Suppress("UNCHECKED_CAST")
        ((values[key] as? Set<String>)?.toMutableSet() ?: defaultValues)

    override fun getInt(key: String?, defaultValue: Int): Int =
        values[key] as? Int ?: defaultValue

    override fun getLong(key: String?, defaultValue: Long): Long =
        values[key] as? Long ?: defaultValue

    override fun getFloat(key: String?, defaultValue: Float): Float =
        values[key] as? Float ?: defaultValue

    override fun getBoolean(key: String?, defaultValue: Boolean): Boolean =
        values[key] as? Boolean ?: defaultValue

    override fun contains(key: String?): Boolean = values.containsKey(key)

    override fun edit(): SharedPreferences.Editor = Editor()

    override fun registerOnSharedPreferenceChangeListener(
        listener: SharedPreferences.OnSharedPreferenceChangeListener?,
    ) {
        if (listener != null) listeners.add(listener)
    }

    override fun unregisterOnSharedPreferenceChangeListener(
        listener: SharedPreferences.OnSharedPreferenceChangeListener?,
    ) {
        if (listener != null) listeners.remove(listener)
    }

    private inner class Editor : SharedPreferences.Editor {
        private val updates = mutableMapOf<String, Any?>()
        private val removals = mutableSetOf<String>()
        private var clear = false

        override fun putString(key: String?, value: String?): SharedPreferences.Editor =
            update(requireNotNull(key), value)

        override fun putStringSet(
            key: String?,
            values: MutableSet<String>?,
        ): SharedPreferences.Editor = update(requireNotNull(key), values?.toSet())

        override fun putInt(key: String?, value: Int): SharedPreferences.Editor =
            update(requireNotNull(key), value)

        override fun putLong(key: String?, value: Long): SharedPreferences.Editor =
            update(requireNotNull(key), value)

        override fun putFloat(key: String?, value: Float): SharedPreferences.Editor =
            update(requireNotNull(key), value)

        override fun putBoolean(key: String?, value: Boolean): SharedPreferences.Editor =
            update(requireNotNull(key), value)

        override fun remove(key: String?): SharedPreferences.Editor = apply {
            removals.add(requireNotNull(key))
        }

        override fun clear(): SharedPreferences.Editor = apply { clear = true }

        override fun commit(): Boolean {
            val changed = mutableSetOf<String>()
            if (clear) {
                changed.addAll(values.keys)
                values.clear()
            }
            for (key in removals) {
                if (values.remove(key) != null) changed.add(key)
            }
            for ((key, value) in updates) {
                values[key] = value
                changed.add(key)
            }
            for (key in changed) {
                for (listener in listeners) {
                    listener.onSharedPreferenceChanged(this@MemorySharedPreferences, key)
                }
            }
            return true
        }

        override fun apply() {
            commit()
        }

        private fun update(key: String, value: Any?): SharedPreferences.Editor = apply {
            updates[key] = value
            removals.remove(key)
        }
    }
}
