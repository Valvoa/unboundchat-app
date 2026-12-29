// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

/**
 * The export session start of one channel. A failed start (cleanup debt, a
 * transient I/O error) used to block bindOwner until a partition quiesce; with
 * a process-owned engine that is the whole app session. bindOwner retries it
 * instead: at most one attempt per call and never sooner than the backoff, so
 * a persistent failure costs one cleanup per interval, not a busy loop.
 */
internal class HermesExportSessionStart(
    private val start: () -> Unit,
    private val now: () -> Long,
) {
    private val gate = Any()
    private var started = false
    private var failures = 0
    private var nextAttemptAt = 0L

    /** Starts or retries the session; false while it is failed or backing off. */
    fun ensure(): Boolean = synchronized(gate) {
        if (started) return@synchronized true
        if (failures > 0 && now() < nextAttemptAt) return@synchronized false
        try {
            start()
            started = true
            failures = 0
        } catch (_: Exception) {
            // The caller reports unavailable; the next attempt waits its turn.
            failures++
            nextAttemptAt = now() + backoff(failures)
        }
        started
    }

    /** A settled partition cleanup proves the session usable again. */
    fun settled() = synchronized(gate) {
        started = true
        failures = 0
    }

    companion object {
        const val FIRST_RETRY_MS = 1_000L
        const val MAX_RETRY_MS = 60_000L

        internal fun backoff(failures: Int): Long =
            minOf(FIRST_RETRY_MS shl (failures - 1).coerceIn(0, 6), MAX_RETRY_MS)
    }
}
