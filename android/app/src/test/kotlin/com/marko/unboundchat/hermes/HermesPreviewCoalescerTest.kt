// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import org.junit.Assert.*
import org.junit.Test

class HermesPreviewCoalescerTest {
    private class Fixture {
        var now = 0L
        var failures = 0
        val released = mutableListOf<Pair<Long, String>>()
        val queued = linkedMapOf<Runnable, Long>()
        val coalescer = HermesPreviewCoalescer({ now }, { task, delay -> queued[task] = now + delay },
            { queued.remove(it) }, { failures++ })
        fun submit(value: String, key: String = "conversation") =
            coalescer.submit(key) { released += now to value }
        fun advance(ms: Long) {
            val end = now + ms
            while (true) {
                val next = queued.filterValues { it <= end }.minByOrNull { it.value } ?: break
                queued.remove(next.key); now = next.value; next.key.run()
            }
            now = end
        }
    }

    @Test fun `first update releases immediately`() {
        val f = Fixture(); f.submit("a")
        assertEquals(listOf(0L to "a"), f.released); assertEquals(0, f.coalescer.pendingCount)
    }

    @Test fun `burst above Android rate releases at most once per window and latest wins`() {
        val f = Fixture()
        // 80 updates at the measured 5.85/s app enqueue rate (one per ~171 ms).
        repeat(80) { f.submit("rev$it"); f.advance(171) }
        f.advance(HermesPreviewCoalescer.WINDOW_MS)
        val times = f.released.map { it.first }
        assertTrue(times.zipWithNext().all { (a, b) -> b - a >= HermesPreviewCoalescer.WINDOW_MS })
        assertTrue("released ${f.released.size}", f.released.size <= 15)
        assertEquals("rev79", f.released.last().second)
        assertEquals(0, f.coalescer.pendingCount); assertTrue(f.queued.isEmpty())
    }

    @Test fun `trailing update always follows the window`() {
        val f = Fixture(); f.submit("a"); f.advance(10); f.submit("b"); f.submit("c")
        assertEquals(1, f.released.size)
        f.advance(989); assertEquals(1, f.released.size)
        f.advance(1); assertEquals(listOf(0L to "a", 1000L to "c"), f.released)
    }

    @Test fun `conversations are spaced so their sum stays below the package rate`() {
        val f = Fixture()
        repeat(5) { f.submit("c$it", "conversation$it") }
        f.advance(5000)
        assertEquals(5, f.released.size)
        val times = f.released.map { it.first }
        assertTrue(times.zipWithNext().all { (a, b) -> b - a >= HermesPreviewCoalescer.SPACING_MS })
    }

    @Test fun `cancel and clear drop pending releases`() {
        val f = Fixture(); f.submit("a"); f.submit("b"); f.coalescer.cancel("conversation")
        f.submit("x", "other"); f.submit("y", "other2"); f.coalescer.clear()
        f.advance(5000)
        assertEquals(listOf("a"), f.released.map { it.second }); assertTrue(f.queued.isEmpty())
    }

    @Test fun `pending conversations are bounded`() {
        val f = Fixture(); f.submit("first", "seed")
        repeat(60) { f.submit("c$it", "conversation$it") }
        assertEquals(HermesPreviewCoalescer.MAX_PENDING, f.coalescer.pendingCount)
    }

    @Test fun `release failures and rejected scheduling are contained`() {
        val f = Fixture()
        f.coalescer.submit("conversation") { throw IllegalStateException("synthetic") }
        assertEquals(1, f.failures)
        var failures = 0
        val rejecting = HermesPreviewCoalescer({ 0 }, { _, _ -> throw IllegalStateException("synthetic") },
            {}, { failures++ })
        rejecting.submit("conversation") {}
        rejecting.submit("conversation") { fail("must not release") }
        assertEquals(1, failures); assertEquals(0, rejecting.pendingCount)
    }
}
