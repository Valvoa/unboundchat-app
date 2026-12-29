// SPDX-License-Identifier: MIT
package com.marko.unboundchat.schedule

import android.os.Bundle
import android.os.Process
import androidx.work.ListenableWorker
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.TimeZone

@Suppress("DEPRECATION")
internal class AgentScheduleWorkerInstrumentedTest : ScheduleNativeFixture() {
    fun testRealHeadlessChannelRearmsAndCancelsOwnedPeriodicWork() {
        val receipt = enqueue()
        await(receipt.guestEntered, "original_guest_entered")
        receipt.command("timeZone")
        val zone = checkNotNull(receipt.routeReplies.poll(5, TimeUnit.SECONDS))
        assertEquals("timeZone", zone.first)
        assertEquals(TimeZone.getDefault().id, zone.second)
        repeat(2) {
            receipt.command("register")
            assertEquals("register", checkNotNull(receipt.routeReplies.poll(5, TimeUnit.SECONDS)).first)
            awaitUniqueWork(active = true)
            receipt.command("unregister")
            assertEquals("unregister", checkNotNull(receipt.routeReplies.poll(5, TimeUnit.SECONDS)).first)
            awaitUniqueWork(active = false)
        }
        receipt.command("finish")
        joinOriginal(receipt)
        assertEquals(ListenableWorker.Result.success(), receipt.result)
        assertEquals(1, receipt.destroys)
        assertFalse(checkNotNull(receipt.jni).isAttached)
    }

    private fun awaitUniqueWork(active: Boolean) {
        val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        do {
            val live = manager.getWorkInfosForUniqueWork("unboundchat_agent_schedule_v2")
                .get(5, TimeUnit.SECONDS).count { !it.state.isFinished }
            if (live == if (active) 1 else 0) return
            Thread.sleep(10)
        } while (System.nanoTime() < until)
        fail("Real unique-work registration did not settle: active=$active")
    }

    fun testCancellationBeforeOriginalBootAdmitsNoEngine() {
        val receipt = enqueue { holdBoot = true }
        await(receipt.bootHeld, "original_boot_enqueued")
        manager.cancelWorkById(receipt.id).result.get(5, TimeUnit.SECONDS)
        await(receipt.stopped, "original_onStopped")
        receipt.releaseQueues()
        joinOriginal(receipt)
        assertNull(receipt.jni)
        assertEquals(0, receipt.destroys)
        assertEquals(1L, receipt.guestEntered.count)
        assertEquals(ListenableWorker.Result.failure(), receipt.result)
        assertFalse(app.harness.admission.isOccupied())
    }

    fun testRepeatedStopAndLateRealChannelCallsCannotSucceedOrReregister() {
        val receipt = enqueue { holdDestroy = true }
        await(receipt.guestEntered, "original_guest_entered")
        manager.cancelWorkById(receipt.id).result.get(5, TimeUnit.SECONDS)
        await(receipt.stopped, "original_onStopped")
        await(receipt.destroyHeld, "original_destroy_enqueued")
        checkNotNull(receipt.worker).onStopped()
        receipt.command("lateCalls")
        await(receipt.lateCalls, "original_guest_late_calls_replied")
        try {
            assertEquals(false, receipt.lateCompleteAccepted)
            assertEquals(false, receipt.lateRegisterAccepted)
            assertTrue(manager.getWorkInfosForUniqueWork("unboundchat_agent_schedule_v2")
                .get(5, TimeUnit.SECONDS).isEmpty())
            assertFalse(receipt.exited.await(20, TimeUnit.MILLISECONDS))
            assertTrue(checkNotNull(receipt.jni).isAttached)
        } finally {
            receipt.releaseQueues()
        }
        joinOriginal(receipt)
        assertEquals(ListenableWorker.Result.failure(), receipt.result)
        assertEquals(1, receipt.destroys)
        assertFalse(checkNotNull(receipt.jni).isAttached)
    }

    fun testInterruptOriginalWorkerWaitStillJoinsOriginalNativeDestruction() {
        val receipt = enqueue { holdDestroy = true }
        await(receipt.guestEntered, "original_guest_entered")
        checkNotNull(receipt.thread).interrupt()
        await(receipt.destroyHeld, "interrupted_original_destroy_enqueued")
        try {
            assertFalse(receipt.exited.await(20, TimeUnit.MILLISECONDS))
            assertTrue(checkNotNull(receipt.jni).isAttached)
            checkNotNull(receipt.thread).interrupt() // Cleanup wait is interrupted too.
        } finally {
            receipt.releaseQueues()
        }
        joinOriginal(receipt)
        assertTrue(receipt.interrupted)
        assertEquals(ListenableWorker.Result.failure(), receipt.result)
        assertEquals(1, receipt.destroys)
        assertTrue(receipt.destructionOnMain)
    }

    fun testOriginalForegroundFutureMustSettleBeforeBootAdmission() {
        val receipt = enqueue { holdForegroundTask = true; holdBoot = true }
        await(receipt.taskHeld, "original_foreground_task_pending")
        await(receipt.foregroundStarted, "original_foreground_future_captured")
        try {
            assertNotNull(receipt.foreground)
            assertFalse(checkNotNull(receipt.foreground).isDone)
            assertNull(receipt.jni)
            assertEquals(1L, receipt.bootHeld.count)
            assertFalse(receipt.exited.await(20, TimeUnit.MILLISECONDS))
        } finally {
            receipt.releaseTask.countDown()
        }
        await(receipt.bootHeld, "original_foreground_joined_then_boot_enqueued")
        assertTrue(checkNotNull(receipt.foreground).isDone)
        assertFalse(receipt.taskHoldExpired)
        manager.cancelWorkById(receipt.id).result.get(5, TimeUnit.SECONDS)
        receipt.releaseQueues()
        joinOriginal(receipt)
        assertNull(receipt.jni)
    }

    /** Host-only capsule: expected app SIGKILL is NOT a passing JUnit case. */
    fun testParentDeathCapsuleHoldsOriginalEngineForHostBirthProof() {
        val receipt = enqueue()
        await(receipt.guestEntered, "original_guest_entered")
        assertTrue(checkNotNull(receipt.jni).isAttached)
        instrumentation.sendStatus(0, Bundle().apply {
            putString("stage", "original_engine_active")
            putInt("appPid", Process.myPid())
            putString("workId", receipt.id.toString())
            putLong("engineId", checkNotNull(receipt.engine).engineId)
        })
        // The controller must prove original PID birth, kill that exact diagnostic app,
        // and join it. Java finally/engine.destroy is not expected after SIGKILL.
        assertTrue("Host parent-death capsule was not executed", CountDownLatch(1).await(30, TimeUnit.SECONDS))
    }
}
