// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

internal interface HermesPreviewState {
    fun credential(job: HermesPreviewJob, now: Long): HermesPreviewCredential?
    fun record(outcome: String, reason: String = "unknown", now: Long) {}
    fun requestRemint(gatewayId: String) {}
}
internal interface HermesPreviewTransport {
    fun fetch(job: HermesPreviewJob, credential: HermesPreviewCredential): HermesPreview?
    fun cancel()
    val lastOutcome: Pair<String, String>? get() = null
}
internal interface HermesPreviewNotifications {
    fun exists(signal: HermesSignal): Boolean
    fun isForeground(): Boolean
    fun replace(signal: HermesSignal, preview: HermesPreview)

    /** Whether this exact event's preview is known to be on screen; Android observes it. */
    fun showsPreview(signal: HermesSignal): Boolean = HermesPreviewDelivery.wasShown(signal)

    /** Android coalesces bursts under its update rate; pure implementations release now. */
    fun throttle(signal: HermesSignal, release: () -> Unit, settled: () -> Unit) {
        try { release() } finally { settled() }
    }

    /** Android waits for its asynchronous enqueue; pure implementations are ready now. */
    fun whenReady(signal: HermesSignal, allowed: () -> Boolean, ready: () -> Unit, settled: () -> Unit): () -> Unit {
        try { ready() } finally { settled() }
        return {}
    }

    fun postIfPresent(signal: HermesSignal, post: () -> Unit) {
        synchronized(HermesPreviewPolicy.lock) {
            // Android cannot make this check and notify atomic with a swipe. A dismissal
            // in this last tiny window can still return silently; no receiver is installed.
            if (isForeground() || !exists(signal)) return
            post()
        }
    }
}

/** No Android or auth client: fetch is outside the privacy lock, publish inside it. */
internal class HermesPreviewRunner(
    private val state: HermesPreviewState,
    private val transport: HermesPreviewTransport,
    private val notifier: HermesPreviewNotifications,
    private val clock: () -> Long,
) {
    @Volatile private var cancelled = false
    @Volatile var lastOutcome: String? = null
        private set
    private var cancelReadiness: () -> Unit = {}
    fun cancel() {
        synchronized(HermesPreviewPolicy.lock) { cancelled = true; cancelReadiness() }
        transport.cancel()
    }
    fun run(job: HermesPreviewJob) {
        lastOutcome = null
        val credential = synchronized(HermesPreviewPolicy.lock) {
            val now = clock()
            if (cancelled || !HermesPreviewPolicy.isFresh(job.receivedAt, now)) {
                state.record("stale_work", now = now); return
            }
            if (HermesPreviewDelivery.wasDismissed(job.signal)) { state.record("dismissed", now = now); return }
            if (notifier.showsPreview(job.signal)) { state.record("shown", now = now); return }
            state.credential(job, now) ?: run { state.record("stale_work", now = now); return }
        }
        val preview = transport.fetch(job, credential)
        if (preview == null) {
            val result = transport.lastOutcome ?: ("malformed_body" to "unknown")
            lastOutcome = result.first
            state.record(result.first, result.second, clock())
            if (HermesPreviewRetry.needsRemint(result.first, result.second)) {
                job.signal.gatewayId?.let(state::requestRemint)
            }
            return
        }
        publish(job, preview) { now -> state.credential(job, now) == credential }
    }

    /** Uses the same last-moment privacy and dismissal guards as legacy. */
    fun runE2e(job: HermesPreviewJob, allowed: () -> Boolean,
        outcome: () -> String = { "network_error" }, fetch: () -> HermesPreview?) {
        lastOutcome = null
        synchronized(HermesPreviewPolicy.lock) {
            if (cancelled || !HermesPreviewPolicy.isFresh(job.receivedAt, clock()) || !allowed()) return
            if (HermesPreviewDelivery.wasDismissed(job.signal)) return
            if (notifier.showsPreview(job.signal)) return
        }
        val preview = fetch() ?: run {
            lastOutcome = outcome()
            state.record(lastOutcome!!, now = clock())
            return
        }
        publish(job, preview) { allowed() }
    }

    private fun publish(job: HermesPreviewJob, preview: HermesPreview, allowed: (Long) -> Boolean) {
        val completed = CountDownLatch(1)
        synchronized(HermesPreviewPolicy.lock) {
            cancelReadiness = HermesPreviewDelivery.publish(job.signal, preview, {
                val now = clock()
                !cancelled && HermesPreviewPolicy.isFresh(job.receivedAt, now) &&
                    allowed(now)
            }, notifier, completed::countDown)
        }
        // Keep WorkManager's operation alive until publication settles; never wait
        // while holding the privacy lock. A stalled main looper cannot extend it.
        try {
            completed.await(HermesPreviewReadiness.TIMEOUT_MS + HermesPreviewCoalescer.WINDOW_MS +
                HermesPreviewCoalescer.SPACING_MS + 100, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            cancel()
            Thread.currentThread().interrupt()
        } finally {
            synchronized(HermesPreviewPolicy.lock) { cancelReadiness(); cancelReadiness = {} }
        }
        val shown = try { notifier.showsPreview(job.signal) } catch (error: RuntimeException) {
            lastOutcome = "publication_pending"
            state.record("publication_pending", now = clock()); return
        }
        if (!shown) {
            val outcome = when {
                cancelled -> "stale_work"
                HermesPreviewDelivery.wasDismissed(job.signal) -> "dismissed"
                notifier.isForeground() -> "app_foreground"
                else -> "publication_pending"
            }
            lastOutcome = outcome
            state.record(outcome, now = clock())
        }
    }
}
