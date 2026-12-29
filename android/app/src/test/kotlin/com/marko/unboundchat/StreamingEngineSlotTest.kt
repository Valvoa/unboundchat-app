// SPDX-License-Identifier: MIT
package com.marko.unboundchat

import org.junit.Assert.*
import org.junit.Test

class StreamingEngineSlotTest {
    private class Engine
    private class Holder(log: MutableList<String>) {
        val engine = Engine()
        init { log.add("dart_started") }
    }

    private class Cache(private val log: MutableList<String>) : StreamingEngineSlot.Cache<Engine> {
        val entries = mutableMapOf<String, Engine>()
        override fun get(id: String) = entries[id]
        override fun put(id: String, engine: Engine) {
            log.add("cached")
            entries[id] = engine
        }
        override fun remove(id: String) {
            log.add("removed")
            entries.remove(id)
        }
    }

    private val log = mutableListOf<String>()
    private val cache = Cache(log)
    private val slot = StreamingEngineSlot<Holder, Engine>(ID, cache) { it.engine }

    @Test fun engineIsStartedAndCachedBeforeTheHostsSuperOnCreate() {
        // super.onCreate restores the FlutterFragment, whose onAttach looks the
        // engine up by id and throws when the entry is missing.
        val holder = slot.beforeHostCreate({ Holder(log) }) { live ->
            assertSame(live.engine, cache.get(ID))
            log.add("super.onCreate")
        }
        assertEquals(listOf("dart_started", "cached", "super.onCreate"), log)
        assertSame(holder, slot.holder)
    }

    @Test fun recreatedHostBorrowsTheSameLiveEngine() {
        val first = slot.beforeHostCreate({ Holder(log) }) {}
        val second = slot.beforeHostCreate({ fail("a live engine must be reused"); Holder(log) }) {
            assertSame(first.engine, cache.get(ID))
        }
        assertSame(first, second)
        assertEquals(1, log.count { it == "dart_started" })
    }

    @Test fun retirementWithdrawsTheEntryAndTheNextHostGetsAFreshEngine() {
        val retired = slot.beforeHostCreate({ Holder(log) }) {}
        slot.withdraw(retired)
        assertNull(cache.get(ID))
        assertNull(slot.holder)
        val fresh = slot.beforeHostCreate({ Holder(log) }) { live ->
            assertSame(live.engine, cache.get(ID))
        }
        assertNotSame(retired, fresh)
        assertNotSame(retired.engine, fresh.engine)
    }

    @Test fun engineDeathAfterRetirementWithdrawsOnce() {
        // retirePrepared withdraws, then engine.destroy() reaches
        // onEngineWillDestroy, which withdraws again.
        val retired = slot.beforeHostCreate({ Holder(log) }) {}
        slot.withdraw(retired)
        slot.withdraw(retired)
        assertEquals(1, log.count { it == "removed" })
    }

    @Test fun aStaleHolderCannotWithdrawItsSuccessor() {
        val old = slot.beforeHostCreate({ Holder(log) }) {}
        slot.withdraw(old)
        val successor = slot.beforeHostCreate({ Holder(log) }) {}
        slot.withdraw(old)
        assertSame(successor.engine, cache.get(ID))
        assertSame(successor, slot.holder)
    }

    @Test fun unexpectedEngineDeathAlsoClearsTheEntry() {
        // onEngineWillDestroy without the retirement path (no prior withdraw).
        val dead = slot.beforeHostCreate({ Holder(log) }) {}
        slot.withdraw(dead)
        assertFalse(cache.entries.containsKey(ID))
    }

    private companion object {
        const val ID = "test/engine"
    }
}
