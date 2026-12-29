// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

enum class HermesSignalKind(val wireName: String) {
    WAKE("wake"),
    TAP("tap"),
    RESYNC("resync"),
}

object HermesAppVisibility {
    private var startedActivityCount = 0

    @Synchronized
    fun onActivityStarted() {
        startedActivityCount++
    }

    @Synchronized
    fun onActivityStopped() {
        startedActivityCount = (startedActivityCount - 1).coerceAtLeast(0)
    }

    @Synchronized
    fun isForeground(): Boolean = startedActivityCount > 0

    @Synchronized
    internal fun resetForTest() {
        startedActivityCount = 0
    }
}

data class HermesSignal(
    val kind: HermesSignalKind,
    val eventType: String? = null,
    val gatewayId: String? = null,
    val channelId: String? = null,
    val eventId: String? = null,
    val cursor: Long? = null,
    val eventClass: String? = null,
    val e2e: Boolean = false,
) {
    fun dataFields(): Map<String, String> {
        if (kind == HermesSignalKind.RESYNC) return emptyMap()
        return linkedMapOf(
            "event_type" to requireNotNull(eventType),
            "gateway_id" to requireNotNull(gatewayId),
            "channel_id" to requireNotNull(channelId),
            "event_id" to requireNotNull(eventId),
            "cursor" to requireNotNull(cursor).toString(),
        ).apply { eventClass?.let { put("event_class", it) } }
    }

    fun persistedMap(): Map<String, Any> = platformMap().toMutableMap().apply {
        eventClass?.let { put("event_class", it) }
    }

    fun platformMap(): Map<String, Any> {
        if (kind == HermesSignalKind.RESYNC) return mapOf("type" to kind.wireName)
        return linkedMapOf<String, Any>("type" to kind.wireName).apply {
            // The transport discriminator must survive storage, delivery and ACK.
            putAll(dataFields().filterKeys { it != "event_class" })
            if (e2e) put("transport", "e2e_v1")
        }
    }

    fun eventKey(): String = if (kind == HermesSignalKind.RESYNC) {
        "resync"
    } else {
        (if (e2e) "e2e_v1\u0000" else "") +
            listOf(eventType, gatewayId, channelId, eventId, cursor).joinToString("\u0000")
    }
}

object HermesSignalParser {
    private const val EVENT_TYPE = "unbound_relay_event"
    private const val MAX_ID_CHARACTERS = 200
    private const val MAX_SAFE_INTEGER = 9_007_199_254_740_991L
    private val allowedKeys = setOf(
        "event_type",
        "gateway_id",
        "channel_id",
        "event_id",
        "cursor",
    )

    fun parseData(data: Map<String, String>): HermesSignal? {
        if (data.keys != allowedKeys && data.keys != allowedKeys + "event_class") return null
        val eventClass = data["event_class"]
        if (eventClass != null && eventClass !in setOf("final", "needs_input")) return null
        val eventType = data["event_type"] ?: return null
        val gatewayId = validId(data["gateway_id"]) ?: return null
        val channelId = validId(data["channel_id"]) ?: return null
        val eventId = validId(data["event_id"]) ?: return null
        val cursor = data["cursor"]?.toLongOrNull() ?: return null
        if (eventType != EVENT_TYPE || cursor !in 0..MAX_SAFE_INTEGER) return null
        return HermesSignal(
            kind = HermesSignalKind.WAKE,
            eventType = eventType,
            gatewayId = gatewayId,
            channelId = channelId,
            eventId = eventId,
            cursor = cursor,
            eventClass = eventClass,
        )
    }

    fun parsePersistedMap(value: Map<*, *>): HermesSignal? {
        if ("event_class" !in value) return parsePlatformMap(value)
        val eventClass = value["event_class"] as? String ?: return null
        if (eventClass !in setOf("final", "needs_input")) return null
        return parsePlatformMap(value.filterKeys { it != "event_class" })
            ?.takeIf { it.kind != HermesSignalKind.RESYNC }
            ?.copy(eventClass = eventClass)
    }

    fun parsePlatformMap(value: Map<*, *>): HermesSignal? {
        val type = value["type"] as? String ?: return null
        if (type == HermesSignalKind.RESYNC.wireName && value.keys == setOf("type")) {
            return HermesSignal(HermesSignalKind.RESYNC)
        }
        val kind = when (type) {
            HermesSignalKind.WAKE.wireName -> HermesSignalKind.WAKE
            HermesSignalKind.TAP.wireName -> HermesSignalKind.TAP
            else -> return null
        }
        val e2e = value["transport"] == "e2e_v1"
        if (value.keys != allowedKeys + "type" + (if (e2e) setOf("transport") else emptySet())) return null
        val data = allowedKeys.associateWith { key -> value[key] as? String ?: return null }
        val signal = parseData(data)?.copy(kind = kind, e2e = e2e) ?: return null
        return signal.takeIf { !e2e || HermesE2eWake.fromSignal(it) != null }
    }

    private fun validId(value: String?): String? {
        return value?.takeIf {
            it.isNotEmpty() &&
                it.codePointCount(0, it.length) <= MAX_ID_CHARACTERS
        }
    }
}

interface HermesSignalStorage {
    fun load(): List<HermesSignal>

    fun save(signals: List<HermesSignal>): Boolean
}

enum class HermesSignalAcknowledgeResult {
    ACKNOWLEDGED,
    ALREADY_ABSENT,
    PERSISTENCE_FAILED,
}

enum class HermesSignalReceiveResult { SAVED, DUPLICATE, PERSISTENCE_FAILED }

class HermesSignalQueue(
    private val storage: HermesSignalStorage,
    private val maximumSize: Int = 32,
) {
    private var signals = storage.load().takeLast(maximumSize)

    init {
        require(maximumSize > 0)
    }

    @Synchronized
    fun pending(): List<HermesSignal> = signals.toList()

    @Synchronized
    fun received(signal: HermesSignal): Boolean {
        return receiveResult(signal) == HermesSignalReceiveResult.SAVED
    }

    @Synchronized
    fun receiveResult(signal: HermesSignal): HermesSignalReceiveResult {
        require(signal.kind == HermesSignalKind.WAKE)
        if (signals.any { it.eventKey() == signal.eventKey() }) return HermesSignalReceiveResult.DUPLICATE
        return if (append(signal)) HermesSignalReceiveResult.SAVED
        else HermesSignalReceiveResult.PERSISTENCE_FAILED
    }

    @Synchronized
    fun tapped(signal: HermesSignal): Boolean {
        require(signal.kind != HermesSignalKind.RESYNC)
        val tap = signal.copy(kind = HermesSignalKind.TAP)
        val updated = signals
            .filterNot { it.eventKey() == tap.eventKey() }
            .toMutableList()
        trimForAppend(updated)
        updated.add(tap)
        if (updated == signals) return true
        return replace(updated)
    }

    @Synchronized
    fun resync(): Boolean {
        val signal = HermesSignal(HermesSignalKind.RESYNC)
        if (signals.any { it.kind == HermesSignalKind.RESYNC }) return false
        return append(signal)
    }

    @Synchronized
    fun acknowledge(signal: HermesSignal): HermesSignalAcknowledgeResult {
        val updated = signals.toMutableList()
        // Dart cannot echo the native-only class. Keep kind in the match so
        // an old wake ACK cannot remove a newer tap for the same event.
        if (!updated.removeAll { it.kind == signal.kind && it.eventKey() == signal.eventKey() }) {
            return HermesSignalAcknowledgeResult.ALREADY_ABSENT
        }
        return if (replace(updated)) {
            HermesSignalAcknowledgeResult.ACKNOWLEDGED
        } else {
            HermesSignalAcknowledgeResult.PERSISTENCE_FAILED
        }
    }

    private fun append(signal: HermesSignal): Boolean {
        val updated = signals.toMutableList()
        trimForAppend(updated)
        updated.add(signal)
        return replace(updated)
    }

    private fun trimForAppend(updated: MutableList<HermesSignal>) {
        if (updated.size < maximumSize) return
        val expendable = updated.indexOfFirst { it.kind != HermesSignalKind.TAP }
        updated.removeAt(if (expendable >= 0) expendable else 0)
    }

    private fun replace(updated: List<HermesSignal>): Boolean {
        if (updated == signals) return false
        if (!storage.save(updated)) return false
        signals = updated.toList()
        return true
    }
}

object HermesNotificationIntent {
    const val ACTION = "com.marko.unboundchat.hermes.OPEN_EVENT"
    const val MARKER_KEY = "hermes_fcm_signal"
    const val TRUSTED_ACTIVITY_ALIAS = "com.marko.unboundchat.HermesNotificationTap"
    private val transportKeys = setOf("from", "collapse_key", "message_type")

    fun extract(
        componentClassName: String?,
        action: String?,
        extras: Map<String, String?>,
    ): HermesSignal? {
        if (
            componentClassName != TRUSTED_ACTIVITY_ALIAS ||
            action != ACTION ||
            extras[MARKER_KEY] != "1"
        ) return null
        val custom = mutableMapOf<String, String>()
        for ((key, value) in extras) {
            if (
                key == MARKER_KEY ||
                key in transportKeys ||
                key.startsWith("google.") ||
                key.startsWith("gcm.")
            ) {
                continue
            }
            if (
                key !in setOf(
                    "event_type",
                    "gateway_id",
                    "channel_id",
                    "event_id",
                    "cursor",
                    "event_class",
                )
            ) {
                return null
            }
            custom[key] = value ?: return null
        }
        return HermesSignalParser.parseData(custom)?.copy(kind = HermesSignalKind.TAP)
    }
}

// Length prefixes keep pairs distinct even when IDs contain separators.
internal fun notificationTagFor(signal: HermesSignal): String =
    "hermes:${requireNotNull(signal.gatewayId).length}:${signal.gatewayId}${signal.channelId}"

internal fun notificationIdFor(signal: HermesSignal): Int = notificationTagFor(signal).hashCode()

/** Persistence is the admission boundary; a failed save leaves the Intent retryable. */
internal object HermesNotificationTapCapture {
    fun capture(signal: HermesSignal, queue: HermesSignalQueue,
                record: (String) -> Unit, emit: (Map<String, Any>) -> Unit,
                clearMarker: () -> Unit): Boolean {
        val saved = try { queue.tapped(signal) } catch (error: RuntimeException) {
            if (signal.e2e) record("tap_persistence_failed")
            return false
        }
        if (signal.e2e) record(if (saved) "tap_persisted" else "tap_persistence_failed")
        if (!saved) return false
        clearMarker()
        emit(signal.platformMap())
        return true
    }
}
