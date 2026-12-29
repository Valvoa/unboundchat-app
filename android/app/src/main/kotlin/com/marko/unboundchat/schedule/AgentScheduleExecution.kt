// SPDX-License-Identifier: MIT
package com.marko.unboundchat.schedule

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** One worker's engine. Boot, dispatch and destruction run on the main queue. */
internal class AgentScheduleExecution(
    private val postMain: (() -> Unit) -> Boolean,
    private val createEngine: () -> Engine,
    private val reportFailure: (String) -> Unit = {},
    private val admission: Admission = Admission(),
) {
    interface Engine {
        fun start(dispatch: (() -> Unit) -> Boolean, complete: (Boolean) -> Unit)
        fun destroy()
        /** True only after successful destruction and original native detach. */
        fun isRetired(): Boolean
    }

    /** One process-local slot strongly retains unknown native cleanup debt. */
    class Admission {
        private var owner: AgentScheduleExecution? = null
        @Synchronized internal fun reserve(candidate: AgentScheduleExecution): Boolean {
            if (owner != null && owner !== candidate) return false
            owner = candidate
            return true
        }
        @Synchronized internal fun release(candidate: AgentScheduleExecution) {
            if (owner === candidate) owner = null
        }
        @Synchronized fun isOccupied(): Boolean = owner != null
    }

    companion object {
        val schedulerAdmission = Admission()
    }

    private val lock = Any()
    private val completed = CountDownLatch(1)
    private val destroyed = CountDownLatch(1)
    @Volatile private var stopped = false
    private var closed = false
    private var bootQueued = false
    private var completionReceived = false
    private var success = false
    private val teardownQueued = AtomicBoolean(false)
    private var engine: Engine? = null
    @Volatile private var cleanupFailure: Throwable? = null

    fun start() {
        synchronized(lock) {
            if (stopped || closed || bootQueued) return
            if (!admission.reserve(this)) {
                stopped = true
                completed.countDown()
                reportFailure("schedule_engine_quarantined")
                return
            }
            bootQueued = true
            if (!postMain(::boot)) {
                stopped = true
                completed.countDown()
                cleanupFailure = IllegalStateException("schedule_main_queue_unavailable")
                admission.release(this) // No boot was admitted to the main queue.
                destroyed.countDown()
            }
        }
    }

    private fun boot() {
        synchronized(lock) { if (stopped || closed) return }
        try {
            // A stop during native construction still owns this engine, but
            // cannot dispatch its isolate after the construction returns.
            val fresh = createEngine()
            synchronized(lock) { engine = fresh }
            if (synchronized(lock) { !stopped && !closed }) fresh.start(::dispatch, ::complete)
        } catch (_: Exception) {
            reportFailure("engine_boot_failed")
            complete(false)
        }
    }

    private fun dispatch(action: () -> Unit): Boolean = synchronized(lock) {
        if (stopped || closed || completionReceived) return false
        action()
        true
    }

    private fun complete(succeeded: Boolean) {
        synchronized(lock) {
            if (stopped || closed || completionReceived) return
            completionReceived = true
            success = succeeded
            completed.countDown()
        }
    }

    fun awaitResult(timeout: Long, unit: TimeUnit): Boolean {
        val finished = completed.await(timeout, unit)
        if (!finished) stop()
        return synchronized(lock) { finished && success && !stopped }
    }

    /** Called by onStopped and every terminal path; never blocks the main queue. */
    fun stop() {
        // onStopped must not wait for an already-admitted main-thread/plugin effect.
        stopped = true
        completed.countDown()
        requestTeardown()
    }

    fun wasSuccessful(): Boolean = synchronized(lock) { success && !stopped }

    fun requestTeardown() {
        if (!teardownQueued.compareAndSet(false, true)) return
        if (!postMain(::destroy)) {
            cleanupFailure = IllegalStateException("schedule_main_queue_unavailable")
            destroyed.countDown()
        }
    }

    private fun destroy() {
        val owned = synchronized(lock) {
            closed = true
            engine
        }
        try {
            owned?.destroy()
            check(owned == null || owned.isRetired()) { "schedule_native_retirement_unproved" }
            synchronized(lock) { engine = null }
            admission.release(this)
        } catch (error: Exception) {
            reportFailure("engine_destroy_failed")
            synchronized(lock) { cleanupFailure = error }
        } finally {
            destroyed.countDown()
        }
    }

    /**
     * Reconciles only an original owner's independently completed explicit repair.
     * Never retries destroy, clears a foreign owner, or equates a failed attempt with retirement.
     */
    fun reconcileRetiredOwner(): Boolean = synchronized(lock) {
        if (!closed || destroyed.count != 0L) return false
        val owned = engine ?: return cleanupFailure == null
        if (!owned.isRetired()) return false
        engine = null
        cleanupFailure = null
        admission.release(this)
        true
    }

    /** The worker joins destruction even when its blocking wait was interrupted. */
    fun awaitCleanup() {
        var interrupted = false
        try {
            while (true) {
                try {
                    destroyed.await()
                    break
                } catch (_: InterruptedException) {
                    interrupted = true
                }
            }
            synchronized(lock) { cleanupFailure }?.let { throw it }
        } finally {
            if (interrupted) Thread.currentThread().interrupt()
        }
    }
}
