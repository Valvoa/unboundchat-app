// SPDX-License-Identifier: MIT
package com.marko.unboundchat

import com.marko.unboundchat.hermes.HermesExportRequests
import org.junit.Assert.*
import org.junit.Test

class StreamingHostRecoveryTest {
    private class Host {
        val recovery = StreamingHostRecovery()
    }

    private val binding = StreamingEngineBinding<Host>(
        { it.recovery.onAttached() },
        { it.recovery.onDetached() },
    )

    @Test fun evictedHostReclaimsEngineOnResumeAndEvictsTheOtherHost() {
        var dartStarts = 0
        var cached: Any? = null
        val cache = object : StreamingEngineSlot.Cache<Any> {
            override fun get(id: String) = cached
            override fun put(id: String, engine: Any) { cached = engine }
            override fun remove(id: String) { cached = null }
        }
        val slot = StreamingEngineSlot<Any, Any>("ui_engine", cache) { it }
        fun create(host: Host) = slot.beforeHostCreate(
            { dartStarts++; Any() },
            { engine ->
                assertSame(engine, cached)
                binding.attach(host)
            },
        )
        val first = Host()
        val second = Host()
        val engine = create(first)
        assertSame(engine, create(second))
        assertSame(second, binding.activity)
        assertFalse(binding.detach(first))

        val recreatedFirst = Host()
        assertTrue("An evicted host must request recreation on resume",
            first.recovery.onResume(true) { assertSame(engine, create(recreatedFirst)) })
        assertSame(recreatedFirst, binding.activity)
        assertFalse(binding.detach(second))

        val recreatedSecond = Host()
        assertTrue(second.recovery.onResume(true) { assertSame(engine, create(recreatedSecond)) })
        assertSame(recreatedSecond, binding.activity)
        assertEquals(1, dartStarts)
    }

    @Test fun newAndAttachedHostsDoNotRecreate() {
        val host = Host()
        host.recovery.onDetached()
        assertFalse(host.recovery.onResume(true) { fail("New host") })
        binding.attach(host)
        assertFalse(host.recovery.onResume(true) { fail("Attached host") })
    }

    @Test fun backgroundEvictionWaitsForResumeAndRequestsOnlyOnce() {
        val first = Host()
        binding.attach(first)
        binding.attach(Host())
        var requests = 0
        assertFalse(first.recovery.onResume(false) { requests++ })
        assertTrue(first.recovery.onResume(true) { requests++ })
        assertFalse(first.recovery.onResume(true) { requests++ })
        assertEquals(1, requests)
    }

    @Test fun staleHostCleanupCannotRetireTheReattachedEngine() {
        val first = Host()
        binding.attach(first)
        binding.detach(first)
        val pendingRetirement = binding.revision
        val second = Host()
        binding.attach(second)
        val recreatedFirst = Host()
        assertTrue(first.recovery.onResume(true) { binding.attach(recreatedFirst) })
        assertFalse(binding.detach(first))
        assertFalse(binding.detach(second))
        assertFalse(binding.canRetire(pendingRetirement))
        assertSame(recreatedFirst, binding.activity)
        assertTrue(binding.detach(recreatedFirst))
        assertTrue(binding.shouldRetire())
    }

    @Test fun pickerResultCanStillBeAnsweredByItsEvictedLaunchingHost() {
        val requests = HermesExportRequests<Any, Host>({ 0L }, binding::setNativeWork)
        val first = Host()
        val second = Host()
        val export = Any()
        binding.attach(first)
        requests.attach(first)
        requests.admit(export)
        var code = -1
        requests.launch(export) { launcher, request ->
            assertSame(first, launcher)
            code = request
        }
        requests.detach(first)
        binding.attach(second)
        requests.attach(second)
        // MainActivity routes this result through its retained holder BEFORE
        // super.onActivityResult, even though another host owns the engine.
        assertSame(export, (requests.result(code) as HermesExportRequests.Delivery.Live).op)
        requests.finish(export)
        assertFalse(binding.nativeWork)
        assertSame(second, binding.activity)
        assertTrue(first.recovery.onResume(true) { binding.attach(Host()) })
        assertFalse(binding.shouldRetire())
    }
}
