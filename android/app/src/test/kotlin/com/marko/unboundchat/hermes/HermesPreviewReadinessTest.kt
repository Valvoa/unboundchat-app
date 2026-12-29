// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import org.junit.Assert.*
import org.junit.Test

class HermesPreviewReadinessTest {
    private class Fixture {
        var now = 0L
        var valid = true
        var present = false
        var delivered = 0
        var failures = 0
        val queued = linkedMapOf<Runnable, Long>()
        val wait = HermesPreviewReadiness({ now }, { task, delay -> queued[task] = now + delay }, { queued.remove(it) }, { failures++ })
        fun start(key: String = "conversation") = wait.await(key, { valid }, { present }, { delivered++ })
        fun advance(ms: Long = 25) {
            now += ms
            val tasks = queued.filterValues { it <= now }.keys.toList()
            tasks.forEach { queued.remove(it); it.run() }
        }
    }
    @Test fun `delayed first generic delivers once after present`() {
        val f = Fixture(); f.start()
        assertEquals(1, f.wait.pendingCount); assertEquals(0, f.delivered)
        f.advance(); assertEquals(0, f.delivered)
        f.present = true; f.advance(); f.advance()
        assertEquals(1, f.delivered); assertEquals(0, f.wait.pendingCount); assertTrue(f.queued.isEmpty())
    }
    @Test fun `old event does not become ready until exact current event appears`() {
        val f = Fixture(); var recordEvent = "old"
        f.wait.await("conversation", { true }, { recordEvent == "current" }, { f.delivered++ })
        f.advance(); assertEquals(0, f.delivered)
        recordEvent = "current"; f.advance(); assertEquals(1, f.delivered)
    }
    @Test fun `superseded cancellation cannot cancel replacement even same event`() {
        val f = Fixture(); val cancelOld = f.start(); val cancelNew = f.start()
        cancelOld(); assertEquals(1, f.wait.pendingCount)
        f.present = true; f.advance(); assertEquals(1, f.delivered)
        cancelNew(); assertEquals(0, f.wait.pendingCount)
    }
    @Test fun `invalid arrival cannot cancel a valid newer registration`() {
        val f = Fixture(); f.start()
        f.wait.await("conversation", { false }, { true }, { fail("invalid delivery") })
        assertEquals(1, f.wait.pendingCount)
        f.present = true; f.advance(); assertEquals(1, f.delivered)
    }
    @Test fun `newer push cancels pending older preview without waiting`() {
        val f = Fixture(); f.start(); f.wait.cancel("conversation")
        f.present = true; f.advance(); assertEquals(0, f.delivered); assertTrue(f.queued.isEmpty())
    }
    @Test fun `privacy account foreground and cancellation while waiting release callback`() {
        for (reason in listOf("privacy", "account", "foreground", "cancel")) {
            val f = Fixture(); val cancel = f.start()
            if (reason == "cancel") cancel() else f.valid = false
            f.present = true; f.advance()
            assertEquals(reason, 0, f.delivered); assertEquals(0, f.wait.pendingCount); assertTrue(f.queued.isEmpty())
        }
    }
    @Test fun `dismissed before readiness expires without creating notification`() {
        val f = Fixture(); f.start()
        repeat(40) { f.advance() }
        assertEquals(0, f.delivered); assertEquals(0, f.wait.pendingCount); assertTrue(f.queued.isEmpty())
    }
    @Test fun `stalled looper cannot publish after deadline even when present`() {
        val f = Fixture(); f.start(); f.present = true; f.advance(1001)
        assertEquals(0, f.delivered); assertTrue(f.queued.isEmpty())
    }
    @Test fun `global revocation cancels every pending callback`() {
        val f = Fixture(); f.start("a"); f.start("b"); f.wait.clear()
        f.present = true; f.advance(); assertEquals(0, f.delivered); assertTrue(f.queued.isEmpty())
    }
    @Test fun `every terminal path signals settlement exactly once`() {
        for (terminal in listOf("ready", "invalid", "timeout", "cancel", "supersede", "clear")) {
            val f = Fixture(); var settled = 0
            val cancel = f.wait.await("conversation", { f.valid }, { f.present }, { f.delivered++ }, { settled++ })
            when (terminal) {
                "ready" -> { f.present = true; f.advance() }
                "invalid" -> { f.valid = false; f.advance() }
                "timeout" -> f.advance(1000)
                "cancel" -> cancel()
                "supersede" -> f.start()
                "clear" -> f.wait.clear()
            }
            cancel(); f.advance(1000)
            assertEquals(terminal, 1, settled)
        }
    }
    @Test fun `callback failures terminate without retries or leaked settlement`() {
        for (point in listOf("admission", "validity", "presence", "delivery")) {
            val f = Fixture(); var settled = 0; var validityCalls = 0
            f.wait.await("conversation", {
                validityCalls++
                if (point == "admission" || point == "validity" && validityCalls > 1) throw IllegalStateException("synthetic")
                true
            }, {
                if (point == "presence") throw IllegalStateException("synthetic")
                true
            }, { if (point == "delivery") throw IllegalStateException("synthetic") }, { settled++ })
            f.advance(1000)
            assertEquals(point, 1, settled); assertEquals(1, f.failures)
            assertEquals(0, f.wait.pendingCount); assertTrue(f.queued.isEmpty())
        }
    }
    @Test fun `rejected handler scheduling releases pending callback`() {
        var failures = 0; var settled = 0
        val wait = HermesPreviewReadiness({ 0 }, { _, _ -> throw IllegalStateException("synthetic") }, {}, { failures++ })
        wait.await("conversation", { true }, { false }, { fail("must not deliver") }, { settled++ })
        assertEquals(0, wait.pendingCount); assertEquals(1, settled); assertEquals(1, failures)
    }
    @Test fun `pending count is bounded across conversations`() {
        val f = Fixture(); repeat(60) { f.start("conversation$it") }
        assertEquals(50, f.wait.pendingCount); assertEquals(50, f.queued.size)
        f.advance(1000); assertEquals(0, f.wait.pendingCount); assertTrue(f.queued.isEmpty())
    }
}
