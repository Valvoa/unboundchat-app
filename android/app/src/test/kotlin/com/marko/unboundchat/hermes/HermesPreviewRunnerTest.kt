// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import org.junit.Assert.assertEquals
import org.junit.Test

class HermesPreviewRunnerTest {
    private val signal = HermesSignal(HermesSignalKind.WAKE, "unbound_relay_event", "g", "c", "e", 1, "final")
    private val job = HermesPreviewJob(signal, "account-generation", 0)
    private val credential = HermesPreviewCredential("g", "d", "secret", 100, "https://relay.test")
    private val preview = HermesPreview("e", "final", "Title", "Sender", "Text", null)

    @org.junit.Before fun resetPreviews() {
        HermesPreviewDelivery.clearShown()
        HermesPreviewDelivery.clearDismissedForTest()
    }

    @Test fun `publication burst is coalesced to one update per window and ends on the latest`() {
        val f = Fixture(); f.coalesce()
        repeat(80) {
            HermesPreviewDelivery.publish(signal, preview.copy(text = "rev$it"), { f.allowed }, f)
            f.advance(171)
        }
        f.advance(HermesPreviewCoalescer.WINDOW_MS)
        assertEquals("rev79", f.postedTexts.last())
        org.junit.Assert.assertTrue("posted ${f.posted}", f.posted <= 15)
    }

    @Test fun `coalesced update rechecks privacy and dismissal when released`() {
        for (change in listOf("privacy", "dismiss", "foreground")) {
            val f = Fixture(); f.coalesce()
            HermesPreviewDelivery.publish(signal, preview.copy(text = "first"), { f.allowed }, f)
            HermesPreviewDelivery.publish(signal, preview.copy(text = "late"), { f.allowed }, f)
            when (change) {
                "privacy" -> f.allowed = false
                "dismiss" -> f.exists = false
                "foreground" -> f.foreground = true
            }
            f.advance(HermesPreviewCoalescer.WINDOW_MS)
            assertEquals(change, listOf<String?>("first"), f.postedTexts)
        }
    }

    @Test fun `dismissed event is not resurrected by a late update`() {
        val f = Fixture(); f.coalesce()
        HermesPreviewDelivery.publish(signal, preview.copy(text = "first"), { f.allowed }, f)
        HermesPreviewDelivery.publish(signal, preview.copy(text = "late"), { f.allowed }, f)
        // The swipe raced the active check: Android still reports the alert.
        HermesPreviewDelivery.markDismissed(signal)
        f.advance(HermesPreviewCoalescer.WINDOW_MS)
        HermesPreviewDelivery.publish(signal, preview.copy(text = "after"), { f.allowed }, f)
        f.advance(HermesPreviewCoalescer.WINDOW_MS)
        assertEquals(listOf<String?>("first"), f.postedTexts)
        f.runner.run(job)
        assertEquals(0, f.fetched)
        // A genuinely newer event of the same conversation may still update.
        val newer = signal.copy(eventId = "e2", cursor = 2)
        HermesPreviewDelivery.publish(newer, preview.copy(eventId = "e2", text = "newer"), { f.allowed }, f)
        f.advance(HermesPreviewCoalescer.WINDOW_MS)
        assertEquals(listOf<String?>("first", "newer"), f.postedTexts)
        // A late, older dismissal cannot lift the newer one.
        HermesPreviewDelivery.markDismissed(newer)
        HermesPreviewDelivery.markDismissed(signal)
        org.junit.Assert.assertTrue(HermesPreviewDelivery.wasDismissed(newer))
    }

    @Test fun `local preview obeys privacy foreground and active notification`() {
        for (blocked in listOf("disabled", "foreground", "dismissed")) {
            val f = Fixture()
            f.allowed = blocked != "disabled"
            f.foreground = blocked == "foreground"
            f.exists = blocked != "dismissed"
            HermesPreviewDelivery.publish(signal, preview, { f.allowed }, f)
            assertEquals(0, f.posted)
        }
    }

    @Test fun `HTTP returning no content after local preview does not overwrite it`() {
        val f = Fixture()
        f.response = null // Both 204 and HTTP failures are decoded as null.
        f.duringFetch = {
            HermesPreviewDelivery.publish(signal, preview, { f.allowed }, f)
            HermesPreviewDelivery.markShown(signal)
        }
        f.runner.run(job)
        assertEquals(1, f.posted)
        f.runner.run(job)
        assertEquals(1, f.fetched)
        assertEquals(1, f.posted)
    }

    @Test fun `E2E builds locally after unlock without legacy HTTP and rechecks privacy`() {
        val f = Fixture()
        var unlocked = false
        var opened = 0
        fun run() = f.runner.runE2e(job, { f.allowed }) {
            opened++
            if (unlocked) preview else null
        }
        run()
        assertEquals(0, f.posted)
        unlocked = true
        run()
        assertEquals(1, f.posted)
        assertEquals(0, f.fetched)
        assertEquals(2, opened)
        val revoked = Fixture()
        revoked.runner.runE2e(job, { revoked.allowed }) {
            revoked.allowed = false
            preview
        }
        assertEquals(0, revoked.posted)
        assertEquals(0, revoked.fetched)
    }

    private fun runRace(change: (Fixture) -> Unit): Fixture {
        val f = Fixture()
        f.duringFetch = { change(f) }
        f.runner.run(job)
        return f
    }
    @Test fun `privacy or account change during fetch cannot publish`() {
        assertEquals(0, runRace { it.allowed = false }.posted)
    }
    @Test fun `cancel during fetch cannot publish`() {
        val f = runRace { it.runner.cancel() }
        assertEquals(0, f.posted)
        assertEquals(1, f.cancelled)
    }
    @Test fun `dismissed or foreground alerts cannot be replaced`() {
        assertEquals(0, runRace { it.exists = false }.posted)
        assertEquals(0, runRace { it.foreground = true }.posted)
    }
    @Test fun `valid response replaces once`() {
        assertEquals(1, runRace {}.posted)
    }
    @Test fun `records content-free outcomes for a refusal and a missing credential`() {
        val refused = Fixture()
        refused.response = null
        refused.result = "http_204" to "recipient_acked"
        refused.runner.run(job)
        assertEquals(listOf("http_204" to "recipient_acked"), refused.outcomes)
        val missing = Fixture()
        missing.allowed = false
        missing.runner.run(job)
        assertEquals(listOf("stale_work" to "unknown"), missing.outcomes)
        assertEquals("unknown", HermesPreviewOutcome.reason("private message text"))
    }
    @Test fun `credential refusal requests a new mint only for known credential reasons`() {
        for (reason in listOf("credential_expired", "generation_changed", "push_revision_changed", "signature_invalid")) {
            val f = Fixture(); f.response = null; f.result = "http_401" to reason
            f.runner.run(job)
            assertEquals(listOf("g"), f.remintRequests)
        }
        for ((outcome, reason) in listOf("http_401" to "internal_error", "http_204" to "credential_expired")) {
            val f = Fixture(); f.response = null; f.result = outcome to reason
            f.runner.run(job)
            assertEquals(emptyList<String>(), f.remintRequests)
        }
    }
    @Test fun `newest event credential rotation and expiry fence late replies`() {
        assertEquals(0, runRace { it.currentCredential = credential.copy(credential = "replacement") }.posted)
        assertEquals(0, runRace { it.now = 100 }.posted)
        assertEquals(0, runRace { it.allowed = false }.posted)
    }
    @Test fun `wrong event or malformed bounds keep generic`() {
        assertEquals(0, runRace { it.response = preview.copy(eventId = "old") }.posted)
        assertEquals(0, runRace { it.response = preview.copy(text = "x".repeat(161)) }.posted)
        assertEquals(0, runRace { it.response = null }.posted)
    }
    @Test fun `disabled before start never fetches`() {
        val f = Fixture(); f.allowed = false; f.runner.run(job)
        assertEquals(0, f.fetched)
    }
    @Test fun `expired wake never fetches even with a live credential`() {
        val f = Fixture()
        f.now = 600_001
        f.currentCredential = credential.copy(expiresAt = Long.MAX_VALUE)
        f.runner.run(job)
        assertEquals(0, f.fetched)
        assertEquals(0, f.posted)
    }
    @Test fun `wake at ten minute boundary still fetches`() {
        val f = Fixture()
        f.now = 600_000
        f.currentCredential = credential.copy(expiresAt = Long.MAX_VALUE)
        f.runner.run(job)
        assertEquals(1, f.fetched)
        assertEquals(1, f.posted)
    }
    @Test fun `dismissal while building replacement prevents post`() {
        val f = Fixture()
        f.beforePost = { f.exists = false }
        f.runner.run(job)
        assertEquals(1, f.replacementsBuilt)
        assertEquals(2, f.existenceChecks)
        assertEquals(0, f.posted)
    }
    @Test fun `waiting worker rechecks revocation cancellation freshness and dismissal`() {
        for (change in listOf("privacy", "credential", "expiry", "foreground", "dismiss", "cancel")) {
            val f = Fixture(); f.deferReady = true
            val worker = Thread { f.runner.run(job) }; worker.start()
            org.junit.Assert.assertTrue(f.readyRegistered.await(1, java.util.concurrent.TimeUnit.SECONDS))
            assertEquals(0, f.posted)
            when (change) {
                "privacy" -> f.allowed = false
                "credential" -> f.currentCredential = credential.copy(credential = "rotated")
                "expiry" -> f.now = 600_001
                "foreground" -> f.foreground = true
                "dismiss" -> f.exists = false
                "cancel" -> f.runner.cancel()
            }
            f.readyCallback?.invoke()
            worker.join(1000); org.junit.Assert.assertFalse(worker.isAlive)
            assertEquals(change, 0, f.posted)
        }
    }
    @Test fun `waiting worker valid completion publishes once`() {
        val f = Fixture(); f.deferReady = true
            val worker = Thread { f.runner.run(job) }; worker.start()
            org.junit.Assert.assertTrue(f.readyRegistered.await(1, java.util.concurrent.TimeUnit.SECONDS))
        assertEquals(0, f.posted); org.junit.Assert.assertTrue(worker.isAlive)
        f.readyCallback?.invoke(); worker.join(1000)
        org.junit.Assert.assertFalse(worker.isAlive); assertEquals(1, f.posted)
    }
    @Test fun `publication settles only after a coalesced post is released`() {
        val f = Fixture(); f.coalesce()
        HermesPreviewDelivery.publish(signal, preview, { f.allowed }, f)
        var settled = 0
        HermesPreviewDelivery.publish(signal, preview.copy(text = "last"), { f.allowed }, f) { settled++ }
        assertEquals(1, f.coalescer!!.pendingCount)
        assertEquals(0, settled)
        f.advance(HermesPreviewCoalescer.WINDOW_MS)
        assertEquals(1, settled)
        assertEquals("last", f.postedTexts.last())
    }
    @Test fun `runner waits for the delayed post before finishing`() {
        val f = Fixture(); f.coalesce()
        HermesPreviewDelivery.publish(signal, preview, { f.allowed }, f)
        f.posted = 0
        f.deferReady = true
        val worker = Thread { f.runner.run(job) }; worker.start()
        try {
            org.junit.Assert.assertTrue(f.readyRegistered.await(1, java.util.concurrent.TimeUnit.SECONDS))
            f.readyCallback?.invoke()
            assertEquals(1, f.coalescer!!.pendingCount)
            org.junit.Assert.assertTrue(worker.isAlive)
            f.advance(HermesPreviewCoalescer.WINDOW_MS)
            worker.join(1000)
            org.junit.Assert.assertFalse(worker.isAlive)
            assertEquals(1, f.posted)
        } finally { f.runner.cancel(); worker.join(1000) }
    }
    @Test fun `delivery failure settles and releases the waiting worker`() {
        val f = Fixture(); f.deferReady = true
        f.beforePost = { throw IllegalStateException("synthetic") }
        val worker = Thread { f.runner.run(job) }; worker.start()
        org.junit.Assert.assertTrue(f.readyRegistered.await(1, java.util.concurrent.TimeUnit.SECONDS))
        org.junit.Assert.assertThrows(IllegalStateException::class.java) { f.readyCallback?.invoke() }
        worker.join(1000)
        org.junit.Assert.assertFalse(worker.isAlive); assertEquals(0, f.posted)
    }
    private inner class Fixture : HermesPreviewState, HermesPreviewTransport, HermesPreviewNotifications {
        val readyRegistered = java.util.concurrent.CountDownLatch(1)
        var deferReady = false
        var readyCallback: (() -> Unit)? = null
        override fun whenReady(signal: HermesSignal, allowed: () -> Boolean, ready: () -> Unit, settled: () -> Unit): () -> Unit {
            if (!deferReady) { try { ready() } finally { settled() }; return {} }
            val callback = { try { ready() } finally { settled() } }
            readyCallback = callback
            readyRegistered.countDown()
            return { if (readyCallback === callback) { readyCallback = null; settled() } }
        }
        var beforePost: () -> Unit = {}
        var replacementsBuilt = 0
        var existenceChecks = 0
        var allowed = true
        var now = 1L
        var currentCredential = credential
        var exists = true
        var foreground = false
        var posted = 0
        val postedTexts = mutableListOf<String?>()
        var coalescer: HermesPreviewCoalescer? = null
        private var clockMs = 0L
        private val queued = linkedMapOf<Runnable, Long>()
        fun coalesce() {
            coalescer = HermesPreviewCoalescer({ clockMs }, { task, delay -> queued[task] = clockMs + delay },
                { queued.remove(it) }, { throw AssertionError("coalescer failure") })
        }
        fun advance(ms: Long) {
            val end = clockMs + ms
            while (true) {
                val next = queued.filterValues { it <= end }.minByOrNull { it.value } ?: break
                queued.remove(next.key); clockMs = next.value; next.key.run()
            }
            clockMs = end
        }
        override fun throttle(signal: HermesSignal, release: () -> Unit, settled: () -> Unit) {
            coalescer?.submit(notificationTagFor(signal), settled, release)
                ?: try { release() } finally { settled() }
        }
        var fetched = 0
        var cancelled = 0
        var response: HermesPreview? = preview
        var result: Pair<String, String>? = null
        val outcomes = mutableListOf<Pair<String, String>>()
        val remintRequests = mutableListOf<String>()
        override val lastOutcome: Pair<String, String>? get() = result
        override fun record(outcome: String, reason: String, now: Long) { outcomes += outcome to reason }
        override fun requestRemint(gatewayId: String) { remintRequests += gatewayId }
        var duringFetch: () -> Unit = {}
        val runner = HermesPreviewRunner(this, this, this) { now }
        override fun credential(job: HermesPreviewJob, now: Long) =
            if (allowed && currentCredential.expiresAt > now) currentCredential else null
        override fun fetch(job: HermesPreviewJob, credential: HermesPreviewCredential): HermesPreview? {
            fetched++; duringFetch(); return response
        }
        override fun cancel() { cancelled++ }
        override fun exists(signal: HermesSignal): Boolean {
            existenceChecks++
            return exists
        }
        override fun isForeground() = foreground
        override fun showsPreview(signal: HermesSignal) = posted > 0 || HermesPreviewDelivery.wasShown(signal)
        override fun replace(signal: HermesSignal, preview: HermesPreview) {
            replacementsBuilt++
            beforePost()
            postIfPresent(signal) { posted++; postedTexts += preview.text }
        }
    }
}
