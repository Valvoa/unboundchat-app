// SPDX-License-Identifier: MIT
package com.marko.unboundchat.schedule

import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

class AgentScheduleExecutionTest {
    private class Fixture(val admission: AgentScheduleExecution.Admission = AgentScheduleExecution.Admission()) {
        val queue = ArrayDeque<() -> Unit>()
        val ownerThread = Thread.currentThread()
        var creates = 0
        var dispatches = 0
        var destroys = 0
        var duringCreate: () -> Unit = {}
        var beforeDispatch: () -> Unit = {}
        var destroyFailure = false
        var retirementProved = true
        var startFailure = false
        var nativeOwner: AgentScheduleExecution.Engine? = null
        var complete: ((Boolean) -> Unit)? = null
        var dispatch: (((() -> Unit)) -> Boolean)? = null
        val failures = mutableListOf<String>()
        val owner = AgentScheduleExecution(
            postMain = { synchronized(queue) { queue.addLast(it) }; true },
            createEngine = {
                assertSame(ownerThread, Thread.currentThread())
                creates++
                duringCreate()
                object : AgentScheduleExecution.Engine {
                    private var destroyReturned = false
                    override fun start(dispatch: (() -> Unit) -> Boolean, complete: (Boolean) -> Unit) {
                        if (startFailure) throw IllegalStateException("synthetic_native_construction_failure")
                        this@Fixture.complete = complete
                        this@Fixture.dispatch = dispatch
                        beforeDispatch()
                        dispatch { dispatches++ }
                    }
                    override fun destroy() {
                        assertSame(ownerThread, Thread.currentThread())
                        destroys++
                        if (destroyFailure) throw IllegalStateException("synthetic_destroy_refusal")
                        destroyReturned = true
                    }
                    override fun isRetired(): Boolean = destroyReturned && retirementProved
                }.also { nativeOwner = it }
            },
            reportFailure = { failures.add(it) },
            admission = admission,
        )
        fun drain() {
            while (true) {
                val next = synchronized(queue) { if (queue.isEmpty()) null else queue.removeFirst() }
                    ?: return
                next()
            }
        }
    }

    @Test fun stopBeforeQueuedBootAdmitsNoEngine() {
        val f = Fixture()
        f.owner.start()
        f.owner.stop()
        f.drain()
        f.owner.awaitCleanup()
        assertEquals(0, f.creates)
        assertEquals(0, f.destroys)
        assertFalse(f.owner.awaitResult(1, TimeUnit.SECONDS))
    }

    @Test fun alreadyStoppedOwnerNeverQueuesBoot() {
        val f = Fixture()
        f.owner.stop()
        f.owner.start()
        f.drain()
        f.owner.awaitCleanup()
        assertEquals(0, f.creates)
    }

    @Test fun stopDuringConstructionDestroysWithoutDispatch() {
        val f = Fixture()
        f.duringCreate = { f.owner.stop() }
        f.owner.start()
        f.drain()
        f.owner.awaitCleanup()
        assertEquals(1, f.creates)
        assertEquals(0, f.dispatches)
        assertEquals(1, f.destroys)
    }

    @Test fun stopBetweenRegistrationAndEntrypointForbidsDispatch() {
        val f = Fixture()
        f.beforeDispatch = { f.owner.stop() }
        f.owner.start()
        f.drain()
        f.owner.awaitCleanup()
        assertEquals(0, f.dispatches)
        assertEquals(1, f.destroys)
    }

    @Test fun repeatedStopAndFinallyDestroyOnceAndIgnoreLateSuccess() {
        val f = Fixture()
        f.owner.start()
        f.drain()
        assertEquals(1, f.dispatches)
        f.owner.stop()
        f.owner.stop()
        f.owner.requestTeardown()
        f.complete!!(true)
        assertFalse(f.owner.awaitResult(1, TimeUnit.SECONDS))
        f.drain()
        f.owner.awaitCleanup()
        f.complete!!(true)
        assertFalse(f.owner.wasSuccessful())
        assertEquals(1, f.destroys)
    }

    @Test fun normalCompleteStillJoinsExactlyOneDestruction() {
        val f = Fixture()
        f.owner.start()
        f.drain()
        f.complete!!(true)
        assertTrue(f.owner.awaitResult(1, TimeUnit.SECONDS))
        f.owner.requestTeardown()
        val joined = CountDownLatch(1)
        val waiter = thread { f.owner.awaitCleanup(); joined.countDown() }
        assertFalse(joined.await(20, TimeUnit.MILLISECONDS))
        f.drain()
        assertTrue(joined.await(1, TimeUnit.SECONDS))
        waiter.join()
        assertTrue(f.owner.wasSuccessful())
        assertEquals(1, f.destroys)
    }

    @Test fun stopAfterCompleteBeforeCleanupCannotReturnSuccess() {
        val f = Fixture()
        f.owner.start()
        f.drain()
        f.complete!!(true)
        assertTrue(f.owner.awaitResult(1, TimeUnit.SECONDS))
        f.owner.stop()
        f.drain()
        f.owner.awaitCleanup()
        assertFalse(f.owner.wasSuccessful())
    }

    @Test fun timeoutRequestsTeardownWithoutRetryingDispatch() {
        val f = Fixture()
        f.owner.start()
        f.drain()
        assertFalse(f.owner.awaitResult(0, TimeUnit.SECONDS))
        f.drain()
        f.owner.awaitCleanup()
        assertEquals(1, f.dispatches)
        assertEquals(1, f.destroys)
    }

    @Test fun interruptedWaitStillJoinsCleanupAndPreservesInterrupt() {
        val f = Fixture()
        f.owner.start()
        f.drain()
        val waiting = CountDownLatch(1)
        val joined = CountDownLatch(1)
        var preserved = false
        val worker = thread {
            var interrupted = false
            try {
                waiting.countDown()
                f.owner.awaitResult(1, TimeUnit.MINUTES)
                fail("Interrupted wait returned success")
            } catch (_: InterruptedException) {
                interrupted = true
                f.owner.stop()
            } finally {
                f.owner.requestTeardown()
                f.owner.awaitCleanup()
                if (interrupted) Thread.currentThread().interrupt()
                preserved = Thread.currentThread().isInterrupted
                joined.countDown()
            }
        }
        assertTrue(waiting.await(1, TimeUnit.SECONDS))
        worker.interrupt()
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(1)
        while (synchronized(f.queue) { f.queue.isEmpty() } && System.nanoTime() < deadline) {
            Thread.yield()
        }
        assertFalse(synchronized(f.queue) { f.queue.isEmpty() })
        assertFalse(joined.await(20, TimeUnit.MILLISECONDS))
        worker.interrupt() // Cleanup wait is interrupted too, but remains owned.
        f.drain()
        assertTrue(joined.await(1, TimeUnit.SECONDS))
        worker.join()
        assertTrue(preserved)
        assertEquals(1, f.destroys)
        assertFalse(f.owner.wasSuccessful())
    }

    @Test fun destroyFailureIsSurfacedRatherThanSuccessfulDrain() {
        val f = Fixture()
        f.owner.start()
        f.drain()
        f.destroyFailure = true
        f.owner.stop()
        f.drain()
        try {
            f.owner.awaitCleanup()
            fail("Expected retained cleanup failure")
        } catch (_: IllegalStateException) { }
        assertEquals(listOf("engine_destroy_failed"), f.failures)
        assertEquals(1, f.destroys)
        assertTrue(f.admission.isOccupied())
        assertFalse(f.owner.reconcileRetiredOwner())
    }

    @Test fun stoppedOrCompletedHeadlessCallbackCannotReregisterWork() {
        val stopped = Fixture()
        stopped.owner.start()
        stopped.drain()
        stopped.owner.stop()
        var registrations = 0
        assertFalse(stopped.dispatch!! { registrations++ })
        stopped.drain()
        stopped.owner.awaitCleanup()
        val completed = Fixture()
        completed.owner.start()
        completed.drain()
        completed.complete!!(true)
        assertFalse(completed.dispatch!! { registrations++ })
        completed.owner.requestTeardown()
        completed.drain()
        completed.owner.awaitCleanup()
        assertEquals(0, registrations)
    }

    @Test fun successfulDestroyWithoutNativeRetirementKeepsOriginalSlot() {
        val admission = AgentScheduleExecution.Admission()
        val original = Fixture(admission)
        original.retirementProved = false
        original.owner.start(); original.drain(); original.owner.stop(); original.drain()
        try { original.owner.awaitCleanup(); fail("Expected native retirement refusal") }
        catch (_: IllegalStateException) { }
        assertTrue(admission.isOccupied())
        val later = Fixture(admission)
        later.owner.start(); later.drain(); later.owner.requestTeardown(); later.drain()
        later.owner.awaitCleanup()
        assertEquals(0, later.creates)
        assertFalse(later.owner.wasSuccessful())
        assertEquals(listOf("schedule_engine_quarantined"), later.failures)
        assertTrue(admission.isOccupied())
        assertFalse(original.owner.reconcileRetiredOwner())
    }

    @Test fun failedDestroyNeverRetriesAndOnlyProvedOriginalRepairReleasesSlot() {
        val admission = AgentScheduleExecution.Admission()
        val original = Fixture(admission)
        original.owner.start(); original.drain()
        original.destroyFailure = true
        original.owner.stop(); original.drain()
        try { original.owner.awaitCleanup(); fail("Expected original cleanup debt") }
        catch (_: IllegalStateException) { }
        original.owner.stop(); original.owner.requestTeardown(); original.drain()
        assertEquals(1, original.destroys)
        assertTrue(admission.isOccupied())
        val foreign = Fixture(admission)
        assertFalse(foreign.owner.reconcileRetiredOwner()) // No joined cleanup; cannot clear original.
        assertTrue(admission.isOccupied())
        // An explicit fixture repair finishes the SAME original engine, not a replacement.
        original.destroyFailure = false
        original.nativeOwner!!.destroy()
        assertTrue(original.owner.reconcileRetiredOwner())
        original.owner.awaitCleanup()
        assertFalse(admission.isOccupied())
        val fresh = Fixture(admission)
        fresh.owner.start(); fresh.drain(); fresh.complete!!(true)
        fresh.owner.requestTeardown(); fresh.drain(); fresh.owner.awaitCleanup()
        assertTrue(fresh.owner.wasSuccessful())
        assertEquals(1, fresh.creates)
    }

    @Test fun slotIsHeldWhileOriginalPostedCleanupStillHasNotRun() {
        val admission = AgentScheduleExecution.Admission()
        val original = Fixture(admission)
        original.owner.start(); original.drain(); original.owner.stop()
        val later = Fixture(admission)
        later.owner.start(); later.drain(); later.owner.requestTeardown(); later.drain()
        later.owner.awaitCleanup()
        assertEquals(0, later.creates)
        assertTrue(admission.isOccupied())
        original.drain(); original.owner.awaitCleanup()
        assertFalse(admission.isOccupied())
    }

    @Test fun constructionFailureAfterOwnerCaptureStillRequiresOriginalRetirement() {
        val f = Fixture()
        f.startFailure = true
        f.destroyFailure = true
        f.owner.start(); f.drain()
        assertFalse(f.owner.awaitResult(1, TimeUnit.SECONDS))
        f.owner.requestTeardown(); f.drain()
        try { f.owner.awaitCleanup(); fail("Expected original construction cleanup debt") }
        catch (_: IllegalStateException) { }
        assertEquals(1, f.creates)
        assertEquals(1, f.destroys)
        assertTrue(f.admission.isOccupied())
        assertEquals(listOf("engine_boot_failed", "engine_destroy_failed"), f.failures)
    }

    @Test fun stopRevokesWithoutBlockingOnAnAlreadyAdmittedDispatchEffect() {
        val f = Fixture()
        f.owner.start(); f.drain()
        val stopReturned = CountDownLatch(1)
        var stopper: Thread? = null
        assertTrue(f.dispatch!! {
            stopper = thread {
                f.owner.stop()
                stopReturned.countDown()
            }
            // This effect owns the dispatch lock; onStopped must remain lightweight.
            assertTrue(stopReturned.await(1, TimeUnit.SECONDS))
            assertTrue(f.admission.isOccupied())
        })
        checkNotNull(stopper).join(1000)
        assertFalse(checkNotNull(stopper).isAlive)
        assertFalse(f.dispatch!! { fail("Stopped owner admitted another effect") })
        f.drain(); f.owner.awaitCleanup()
        assertFalse(f.owner.wasSuccessful())
        assertFalse(f.admission.isOccupied())
        assertEquals(1, f.destroys)
    }
}
