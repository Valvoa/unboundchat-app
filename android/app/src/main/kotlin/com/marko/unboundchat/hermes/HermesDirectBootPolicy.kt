// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

/** No transport identities cross this boundary while credential storage is locked. */
internal class HermesDirectBootPolicy(private val port: Port) {
    companion object {
        fun recoveryReason(outcome: String) =
            if (outcome == "timeout") "direct_boot_recovery_timed_out" else "direct_boot_recovery_failed"

        fun isMessage(data: Map<String, String>): Boolean =
            HermesE2eWake.parse(data) != null || HermesSignalParser.parseData(data) != null
    }

    interface Port {
        fun unlocked(): Boolean
        fun pending(): Boolean
        fun pending(value: Boolean)
        fun observeUnlock()
        fun enabled(): Boolean
        fun post()
        fun cancel()
        fun recover()
        fun record(reason: String)
    }

    fun receive(): Boolean = try { receiveGuarded() } catch (error: RuntimeException) {
        port.record("direct_boot_failed")
        if (port.unlocked()) { afterUnlock(); false } else true
    }

    private fun receiveGuarded(): Boolean {
        if (port.unlocked()) {
            afterUnlock()
            return false
        }
        port.record("direct_boot_received")
        port.pending(true)
        port.observeUnlock()
        if (!port.enabled()) {
            port.record("channel_disabled")
            if (port.unlocked()) afterUnlock()
            return true
        }
        port.post()
        port.record("direct_boot_posted")
        // Unlock can race notify(), including the unlock broadcast itself.
        if (port.unlocked()) afterUnlock()
        return true
    }

    fun afterUnlock() = reportFailure {
        if (port.unlocked() && port.pending()) port.recover()
    }

    fun recovered(): Boolean = try {
        if (!port.unlocked()) false else {
            if (port.pending()) {
                port.cancel()
                port.record("direct_boot_cancelled")
                port.pending(false)
            }
            true
        }
    } catch (error: RuntimeException) {
        port.record("direct_boot_failed")
        false
    }

    private fun reportFailure(action: () -> Unit) {
        try { action() } catch (error: RuntimeException) { port.record("direct_boot_failed") }
    }
}

/** Authenticated recovery candidates exist only in memory after unlock. */
internal data class HermesRecoveredPreview(
    val signal: HermesSignal, val preview: HermesPreview, val wake: HermesSignal,
) {
    companion object {
        fun parse(raw: Any?, gateway: String?): HermesRecoveredPreview? {
            val row = raw as? Map<*, *> ?: return null
            fun integer(key: String): Long? = when (val value = row[key]) {
                is Long -> value
                is Int -> value.toLong()
                else -> null
            }
            val cursor = integer("cursor")?.takeIf { it > 0 } ?: return null
            val epoch = integer("epoch") ?: return null
            val wake = HermesE2eWake.parse(mapOf("v" to "1", "binding" to (gateway ?: ""),
                "device" to (row["device"] as? String ?: ""),
                "epoch" to epoch.toString(), "cursor" to cursor.toString())) ?: return null
            val (signal, content) = HermesPreviewPolicy.localPreview(
                row.filterKeys { it !in setOf("cursor", "device", "epoch") }) ?: return null
            if (signal.gatewayId != gateway) return null
            return HermesRecoveredPreview(signal.copy(cursor = cursor, e2e = true), content, wake.signal())
        }
    }
}
