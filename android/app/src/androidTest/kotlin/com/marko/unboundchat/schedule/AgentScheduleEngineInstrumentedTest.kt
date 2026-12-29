// SPDX-License-Identifier: MIT
package com.marko.unboundchat.schedule

import android.app.Activity
import android.content.Intent
import android.test.InstrumentationTestCase
import androidx.work.ListenableWorker
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import com.marko.unboundchat.MainActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterJNI
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Uses actual Android WorkManager, main Handler, FlutterEngine and JNI. No mock engine. */
@Suppress("DEPRECATION")
internal class AgentScheduleEngineInstrumentedTest : ScheduleNativeFixture() {
    fun testNormalCompletionJoinsRealDetachAndLeavesIndependentEngineAlive() {
        val independentJni = FlutterJNI()
        var independent: FlutterEngine? = null
        instrumentation.runOnMainSync {
            independent = FlutterEngine(app, null, independentJni, null, false)
            assertTrue(independentJni.isAttached)
        }
        try {
            val receipt = enqueue()
            await(receipt.guestEntered, "original_guest_entered")
            receipt.command("finish")
            joinOriginal(receipt)
            assertEquals(ListenableWorker.Result.success(), receipt.result)
            assertEquals(1, receipt.destroys)
            assertTrue(receipt.destructionOnMain)
            assertFalse(checkNotNull(receipt.jni).isAttached)
            assertTrue(independentJni.isAttached)
            assertFalse(app.harness.admission.isOccupied())
        } finally {
            instrumentation.runOnMainSync { checkNotNull(independent).destroy() }
            assertFalse(independentJni.isAttached)
        }
    }

    fun testStopDuringOriginalNativeConstructionForbidsEntrypointAndDestroysOnce() {
        val receipt = enqueue { holdConstruction = true }
        try {
            await(receipt.constructionHeld, "original_native_construction")
            assertTrue(checkNotNull(receipt.jni).isAttached)
            manager.cancelWorkById(receipt.id).result.get(5, TimeUnit.SECONDS)
            await(receipt.stopped, "original_onStopped")
            assertEquals(1L, receipt.guestEntered.count)
        } finally {
            receipt.releaseQueues()
        }
        joinOriginal(receipt)
        assertEquals(ListenableWorker.Result.failure(), receipt.result)
        assertEquals(1, receipt.destroys)
        assertTrue(receipt.destructionOnMain)
        assertFalse(checkNotNull(receipt.jni).isAttached)
        assertEquals(1L, receipt.guestEntered.count)
    }

    fun testHeldOriginalNativeCleanupPreventsWorkerExitAndKeepsAdmission() {
        val receipt = enqueue { holdDestroy = true }
        await(receipt.guestEntered, "original_guest_entered")
        manager.cancelWorkById(receipt.id).result.get(5, TimeUnit.SECONDS)
        await(receipt.destroyHeld, "original_destroy_enqueued")
        try {
            assertFalse(receipt.exited.await(20, TimeUnit.MILLISECONDS))
            assertTrue(checkNotNull(receipt.jni).isAttached)
            assertTrue(app.harness.admission.isOccupied())
        } finally {
            receipt.releaseQueues()
        }
        joinOriginal(receipt)
        assertEquals(1, receipt.destroys)
        assertTrue(receipt.destructionOnMain)
        assertFalse(checkNotNull(receipt.jni).isAttached)
        assertFalse(app.harness.admission.isOccupied())
    }

    fun testActualPluginDetachFailureRetainsOriginalJniAndRefusesNextWorker() {
        val original = enqueue { throwOnDetach = true }
        await(original.guestEntered, "original_guest_entered")
        manager.cancelWorkById(original.id).result.get(5, TimeUnit.SECONDS)
        joinOriginal(original)
        assertEquals(ListenableWorker.Result.failure(), original.result)
        assertTrue(checkNotNull(original.jni).isAttached)
        assertEquals(1L, original.retired.count)
        assertTrue(app.harness.admission.isOccupied())
        assertFalse(checkNotNull(original.worker).execution.reconcileRetiredOwner())
        val later = enqueue()
        joinOriginal(later)
        assertEquals(ListenableWorker.Result.failure(), later.result)
        assertNull(later.jni)
        assertEquals(0, later.destroys)
        assertTrue(app.harness.admission.isOccupied())
        // Explicit repair of this fixture's known throwing plugin, never a blind native retry.
        instrumentation.runOnMainSync { original.repairOriginalPluginFailure() }
        assertFalse(checkNotNull(original.jni).isAttached)
        assertFalse(app.harness.admission.isOccupied())
    }
}

/** Shared finite fixture, compiled only for the explicit diagnostic target. */
@Suppress("DEPRECATION")
internal abstract class ScheduleNativeFixture : InstrumentationTestCase() {
    protected lateinit var app: AgentScheduleProbeApplication
    protected lateinit var manager: WorkManager
    private var activity: Activity? = null
    private val receipts = ArrayList<ProbeReceipt>(2)

    override fun setUp() {
        super.setUp()
        app = instrumentation.targetContext.applicationContext as AgentScheduleProbeApplication
        check(app.packageName.endsWith(".scheduleprobe"))
        assertFalse(app.harness.admission.isOccupied())
        // Visible diagnostic activity allows genuine foreground service admission on API36.
        activity = instrumentation.startActivitySync(
            Intent(app, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        )
        manager = WorkManager.getInstance(app)
    }

    protected fun enqueue(configure: ProbeReceipt.() -> Unit = {}): ProbeReceipt {
        check(receipts.size < 2)
        val request = OneTimeWorkRequestBuilder<AgentScheduleWorker>().build()
        val receipt = app.harness.install(request.id).apply(configure)
        receipts.add(receipt)
        manager.enqueue(request).result.get(5, TimeUnit.SECONDS)
        await(receipt.entered, "original_worker_entered")
        return receipt
    }

    protected fun await(latch: CountDownLatch, stage: String) {
        assertTrue(stage, latch.await(5, TimeUnit.SECONDS))
    }

    protected fun joinOriginal(receipt: ProbeReceipt) {
        await(receipt.exited, "original_worker_terminal_result")
        app.joinOriginalWorkerTask() // Runs only after the original doWork executor action returned.
        assertNotNull(receipt.result)
        assertTrue(checkNotNull(receipt.foreground).isDone)
        checkNotNull(receipt.foreground).get(5, TimeUnit.SECONDS) // Prove setup success, not just terminality.
        if (receipt.jni != null && !receipt.throwOnDetach) {
            assertEquals(0L, receipt.retired.count)
            assertFalse(checkNotNull(receipt.jni).isAttached)
        }
    }

    override fun tearDown() {
        var failure: Throwable? = null
        try {
            for (receipt in receipts) {
                try {
                    receipt.releaseQueues()
                    manager.cancelWorkById(receipt.id).result.get(5, TimeUnit.SECONDS)
                    joinOriginal(receipt)
                    if (receipt.throwOnDetach && receipt.jni?.isAttached == true) {
                        instrumentation.runOnMainSync { receipt.repairOriginalPluginFailure() }
                    }
                    if (receipt.jni != null) assertFalse(checkNotNull(receipt.jni).isAttached)
                } catch (error: Throwable) {
                    if (failure == null) failure = error else failure.addSuppressed(error)
                }
            }
            instrumentation.runOnMainSync { activity?.finish() }
            instrumentation.waitForIdleSync()
            assertFalse("Unknown original engine debt remains", app.harness.admission.isOccupied())
        } finally {
            super.tearDown()
        }
        failure?.let { throw it }
    }
}
