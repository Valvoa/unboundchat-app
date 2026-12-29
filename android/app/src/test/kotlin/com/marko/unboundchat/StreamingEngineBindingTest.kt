// SPDX-License-Identifier: MIT
package com.marko.unboundchat

import org.junit.Assert.*
import org.junit.Test

class StreamingEngineBindingTest {
    @Test fun liveRunSurvivesActivityRecreation() {
        val binding = StreamingEngineBinding<Any>()
        val first = Any()
        binding.attach(first)
        binding.setOwner(true)
        assertTrue(binding.detach(first))
        assertNull(binding.activity)
        assertFalse(binding.shouldRetire())
        val second = Any()
        binding.attach(second)
        assertSame(second, binding.activity)
        assertFalse(binding.shouldRetire())
    }

    @Test fun backWithoutRunRetiresEngine() {
        val binding = StreamingEngineBinding<Any>()
        val host = Any()
        binding.attach(host)
        binding.detach(host)
        assertTrue(binding.shouldRetire())
        binding.dispose()
        assertFalse(binding.shouldRetire())
    }

    @Test fun lastLeaseRetiresDetachedEngine() {
        val binding = StreamingEngineBinding<Any>()
        val host = Any()
        binding.attach(host)
        binding.setOwner(true)
        binding.detach(host)
        assertFalse(binding.shouldRetire())
        binding.setOwner(false)
        assertTrue(binding.shouldRetire())
    }

    @Test fun staleDetachCannotRemoveNewHost() {
        val binding = StreamingEngineBinding<Any>()
        val first = Any()
        val second = Any()
        binding.attach(first)
        assertTrue(binding.detach(first))
        binding.attach(second)
        assertFalse(binding.detach(first))
        assertSame(second, binding.activity)
        assertTrue(binding.detach(second))
        assertFalse(binding.detach(second))
    }

    @Test fun attachedIdleEngineDoesNotRetire() {
        val binding = StreamingEngineBinding<Any>()
        binding.attach(Any())
        binding.setOwner(false)
        assertFalse(binding.shouldRetire())
    }

    @Test fun detachReplyCannotRetireAReattachedHost() {
        val binding = StreamingEngineBinding<Any>()
        val first = Any()
        binding.attach(first)
        binding.detach(first)
        val pendingRevision = binding.revision
        val second = Any()
        binding.attach(second)
        binding.detach(second)
        assertTrue(binding.shouldRetire())
        assertNotEquals(pendingRevision, binding.revision)
        assertFalse(binding.canRetire(pendingRevision))
        assertTrue(binding.canRetire(binding.revision))
    }

    @Test fun channelsAttachOncePerHostAndDetachOnlyTheirExactHost() {
        val attached = mutableListOf<Any>()
        val detached = mutableListOf<Any>()
        val binding = StreamingEngineBinding<Any>({ attached.add(it) }, { detached.add(it) })
        val first = Any()
        val second = Any()
        binding.attach(first)
        binding.attach(first)
        assertEquals(listOf(first), attached)
        assertTrue(binding.detach(first))
        assertNull(binding.activity)
        binding.attach(second)
        assertFalse(binding.detach(first))
        assertEquals(listOf(first), detached)
        assertTrue(binding.detach(second))
        assertEquals(listOf(first, second), attached)
        assertEquals(listOf(first, second), detached)
    }

    @Test fun replacementHostSettlesOldChannelsBeforeAttachingNewOnes() {
        val calls = mutableListOf<String>()
        val binding = StreamingEngineBinding<Any>(
            { calls.add("attach") }, { calls.add("detach") },
        )
        val first = Any()
        val second = Any()
        binding.attach(first)
        binding.attach(second)
        assertSame(second, binding.activity)
        assertEquals(listOf("attach", "detach", "attach"), calls)
        assertFalse(binding.detach(first))
        assertEquals(3, calls.size)
    }

    @Test fun exportPickerKeepsTheDetachedEngine() {
        // Don't keep activities destroys the host while DocumentsUI is open;
        // the result arrives in the recreated host, so the engine must stay.
        val binding = StreamingEngineBinding<Any>()
        val host = Any()
        binding.attach(host)
        binding.setNativeWork(true)
        binding.detach(host)
        assertFalse(binding.shouldRetire())
        val pendingRevision = binding.revision
        binding.setNativeWork(false)
        assertTrue(binding.shouldRetire())
        assertFalse(binding.canRetire(pendingRevision))
        assertTrue(binding.canRetire(binding.revision))
    }

    @Test fun nativeWorkSettledByEngineTeardownIsIgnored() {
        val binding = StreamingEngineBinding<Any>()
        binding.setNativeWork(true)
        binding.setNativeWork(false)
        binding.dispose()
        binding.setNativeWork(true)
        assertFalse(binding.nativeWork)
        assertFalse(binding.shouldRetire())
    }

    @Test(expected = IllegalStateException::class)
    fun deadEngineCannotBeAttached() {
        val binding = StreamingEngineBinding<Any>()
        binding.dispose()
        binding.attach(Any())
    }
}
