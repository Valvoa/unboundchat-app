// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

/**
 * Activity-result bookkeeping for exports whose picker can outlive the
 * activity that launched it (Don't keep activities, low memory). The result
 * then arrives in the recreated activity, so a host detaching ends nothing.
 *
 * Each picker gets its own request code. A request that ends while its picker
 * may still be open leaves only a stale code: its late result is swallowed,
 * can never complete a newer request, and never blocks one. Pure, so JVM tests
 * drive every terminal outcome.
 */
internal class HermesExportRequests<Op : Any, Host : Any>(
    private val now: () -> Long,
    private val onBusyChanged: (Boolean) -> Unit = {},
) {
    sealed interface Delivery<out Op> {
        data class Live<Op>(val op: Op) : Delivery<Op>
        /** A request that already ended; swallow it, never pass it on. */
        object Stale : Delivery<Nothing>
        /** Not one of ours (another plugin's request code). */
        object Foreign : Delivery<Nothing>
    }

    private class Slot<Op>(var op: Op?, var since: Long)

    private val inFlight = linkedSetOf<Op>()
    private val slots = linkedMapOf<Int, Slot<Op>>()
    private var admittedAt = 0L
    private var next = 0

    /** From admission until its picker returns; at most one at a time. */
    var waiting: Op? = null
        private set

    /** The Activity that can launch or close pickers right now. */
    var host: Host? = null
        private set

    fun attach(next: Host) {
        check(host == null || host === next)
        host = next
    }

    /**
     * A host leaving ends nothing. Under Don't keep activities the picker's
     * result is delivered to the recreated host, which attaches first.
     */
    fun detach(leaving: Host) {
        if (host === leaving) host = null
    }

    val busy: Boolean get() = inFlight.isNotEmpty()

    fun inFlight(): List<Op> = inFlight.toList()

    fun canAdmit(): Boolean = waiting == null && inFlight.size < MAX_IN_FLIGHT

    fun admit(op: Op) {
        check(canAdmit())
        val wasBusy = busy
        inFlight.add(op)
        waiting = op
        admittedAt = now()
        if (!wasBusy) onBusyChanged(true)
    }

    /**
     * Reserves a free request code for the waiting [op] and runs [start] with
     * the current host and that code. Returns false with no host or when every
     * code is still outstanding. A failed start frees the code again: no
     * picker can answer it.
     */
    fun launch(op: Op, start: (Host, Int) -> Unit): Boolean {
        check(waiting === op && slots.values.none { it.op === op })
        val launcher = host ?: return false
        purgeStale()
        val code = (0 until CODES).map { BASE + (next + it) % CODES }
            .firstOrNull { it !in slots } ?: return false
        next = (code - BASE + 1) % CODES
        slots[code] = Slot(op, now())
        try {
            start(launcher, code)
        } catch (error: Exception) {
            slots.remove(code)
            throw error
        }
        return true
    }

    /** True while [op]'s only remaining work is a picker that may never return. */
    fun awaitsPicker(op: Op): Boolean = waiting === op && slots.values.any { it.op === op }

    fun result(code: Int): Delivery<Op> {
        val slot = slots.remove(code) ?: return Delivery.Foreign
        val op = slot.op ?: return Delivery.Stale
        if (waiting === op) waiting = null
        return Delivery.Live(op)
    }

    /**
     * A terminal outcome for [op]. Returns the request code of a picker that
     * may still be open, so the caller can try to close it.
     */
    fun finish(op: Op): Int? {
        if (waiting === op) waiting = null
        var open: Int? = null
        for ((code, slot) in slots) {
            if (slot.op === op) {
                slot.op = null
                slot.since = now()
                open = code
            }
        }
        if (inFlight.remove(op) && inFlight.isEmpty()) onBusyChanged(false)
        return open
    }

    /** The waiting request past [PICKER_DEADLINE_MS]; the caller fails it. */
    fun overdue(): Op? = waiting?.takeIf { now() - admittedAt >= PICKER_DEADLINE_MS }

    /** Engine destruction: every unreplied request, then nothing is left. */
    fun dispose(): List<Op> {
        val ended = inFlight.toList()
        inFlight.clear()
        waiting = null
        slots.clear()
        host = null
        return ended
    }

    private fun purgeStale() {
        val cutoff = now() - STALE_RETENTION_MS
        slots.entries.removeAll { it.value.op == null && it.value.since <= cutoff }
    }

    companion object {
        /** The band of request codes; unknown codes fall through to plugins. */
        const val BASE = 62391
        const val CODES = 8
        const val MAX_IN_FLIGHT = 2

        /**
         * A native bound on a picker nobody answers. Dart's own UI deadline
         * (2 min) normally cancels first; this one frees the engine even if
         * Dart never does. Ending a request leaves the controller fence, so
         * a late selection cannot write.
         */
        const val PICKER_DEADLINE_MS = 5L * 60 * 1000

        /** How long a stale code stays reserved for a late, swallowed result. */
        const val STALE_RETENTION_MS = 30L * 60 * 1000
    }
}
