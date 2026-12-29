// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

/** Mailbox hints contain no conversation or message identity. Never pass them
 * to a legacy relay fetch or treat their cursor as authenticated stream state. */
internal data class HermesE2eWake(val binding: String, val device: String, val epoch: Long, val cursor: Long) {
    fun signal() = HermesSignal(HermesSignalKind.WAKE, "unbound_relay_event", binding,
        "e2e", "e2e:$device:$epoch:$cursor", cursor, e2e = true)

    /** Native context is local authority; payloads cannot enroll bindings. */
    fun admit(gateways: Set<String>, record: (String) -> Unit): Boolean {
        if (binding in gateways) return true
        record(if (gateways.isEmpty()) "context_empty" else "binding_unknown")
        return false
    }

    companion object {
        const val INTENT_MARKER = "e2e_v1"
        private const val MAX_SAFE = 9_007_199_254_740_991L
        fun parse(data: Map<String, String>, record: (String) -> Unit = {}): HermesE2eWake? {
            fun invalid(): HermesE2eWake? { record("payload_invalid"); return null }
            if (data.keys != setOf("v", "binding", "device", "epoch", "cursor") || data["v"] != "1") return invalid()
            val binding = data["binding"]?.takeIf { it.matches(Regex("gw-[A-Za-z0-9_-]{1,80}")) } ?: return invalid()
            val device = data["device"]?.takeIf { it.matches(Regex("[0-9a-f]{32}")) } ?: return invalid()
            val epoch = data["epoch"]?.toLongOrNull()?.takeIf { it in 1..MAX_SAFE } ?: return invalid()
            val cursor = data["cursor"]?.toLongOrNull()?.takeIf { it in 0..MAX_SAFE } ?: return invalid()
            if (data["epoch"] != epoch.toString() || data["cursor"] != cursor.toString()) return invalid()
            return HermesE2eWake(binding, device, epoch, cursor)
        }

        fun extractTap(component: String?, action: String?, extras: Map<String, String?>): HermesSignal? {
            if (extras[HermesNotificationIntent.MARKER_KEY] != INTENT_MARKER) return null
            val signal = HermesNotificationIntent.extract(component, action,
                extras + (HermesNotificationIntent.MARKER_KEY to "1"))?.copy(e2e = true) ?: return null
            return signal.takeIf { fromSignal(it) != null }
        }

        fun fromSignal(signal: HermesSignal): HermesE2eWake? {
            if (!signal.e2e || signal.channelId != "e2e" || signal.eventType != "unbound_relay_event") return null
            val parts = signal.eventId?.split(':') ?: return null
            if (parts.size != 4 || parts[0] != "e2e") return null
            val hint = parse(mapOf("v" to "1", "binding" to (signal.gatewayId ?: return null),
                "device" to parts[1], "epoch" to parts[2], "cursor" to parts[3])) ?: return null
            return hint.takeIf { it.cursor == signal.cursor }
        }
    }
}
