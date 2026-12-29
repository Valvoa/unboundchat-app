// SPDX-License-Identifier: MIT
package com.marko.unboundchat.schedule

import android.app.Application
import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.work.Configuration
import androidx.work.ListenableWorker
import androidx.work.WorkerFactory
import androidx.work.WorkerParameters
import com.google.common.util.concurrent.ListenableFuture
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterJNI
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Exists only in the opt-in isolated, networkless publicDebug target. */
class AgentScheduleProbeApplication : Application(), Configuration.Provider {
    internal val harness = ProbeHarness()
    private val taskExecutor = Executors.newSingleThreadExecutor()
    private val workerExecutor = Executors.newSingleThreadExecutor()
    override val workManagerConfiguration: Configuration
        get() = Configuration.Builder()
            .setExecutor(workerExecutor)
            .setWorkerFactory(object : WorkerFactory() {
                override fun createWorker(context: Context, name: String, parameters: WorkerParameters): ListenableWorker? {
                    if (name != AgentScheduleWorker::class.java.name) return null
                    val receipt = harness.receiptFor(parameters.id)
                    return AgentScheduleWorker(context, parameters, receipt.dependencies)
                }
            })
            .setTaskExecutor(Executor { action ->
                taskExecutor.execute {
                    harness.awaitTaskAdmission()
                    action.run()
                }
            })
            .build()

    /** The public Worker future can be cancelled early; this marker joins its actual executor task. */
    internal fun joinOriginalWorkerTask() {
        workerExecutor.submit {}.get(5, TimeUnit.SECONDS)
    }
}

/** One original request; no unbounded callbacks, queues, histories or user payloads. */
internal class ProbeHarness {
    val admission = AgentScheduleExecution.Admission()
    private var current: ProbeReceipt? = null
    @Synchronized fun install(id: UUID): ProbeReceipt {
        check(current == null || current!!.exited.count == 0L)
        return ProbeReceipt(id, admission).also { current = it }
    }
    @Synchronized fun receiptFor(id: UUID): ProbeReceipt {
        return checkNotNull(current).also { check(it.id == id) { "probe_foreign_request" } }
    }
    fun awaitTaskAdmission() {
        val receipt = synchronized(this) { current } ?: return
        if (receipt.holdForegroundTask && receipt.entered.count == 0L) {
            receipt.taskHeld.countDown()
            if (!receipt.releaseTask.await(5, TimeUnit.SECONDS)) receipt.taskHoldExpired = true
            // A diagnostic timeout must still run/join the original queued action.
        }
    }
}

internal class ProbeReceipt(val id: UUID, admission: AgentScheduleExecution.Admission) {
    private val main = Handler(Looper.getMainLooper())
    val entered = CountDownLatch(1)
    val foregroundStarted = CountDownLatch(1)
    val nativeCreated = CountDownLatch(1)
    val constructionHeld = CountDownLatch(1)
    val releaseConstruction = CountDownLatch(1)
    val guestEntered = CountDownLatch(1)
    val bootHeld = CountDownLatch(1)
    val destroyHeld = CountDownLatch(1)
    val entryHeld = CountDownLatch(1)
    val releaseEntry = CountDownLatch(1)
    val stopped = CountDownLatch(1)
    val exited = CountDownLatch(1)
    val retired = CountDownLatch(1)
    val lateCalls = CountDownLatch(1)
    val routeReplies = ArrayBlockingQueue<Pair<String, String?>>(4)
    val taskHeld = CountDownLatch(1)
    val releaseTask = CountDownLatch(1)
    @Volatile var holdConstruction = false
    @Volatile var taskHoldExpired = false
    @Volatile var holdBoot = false
    @Volatile var holdDestroy = false
    @Volatile var holdEntrypoint = false
    @Volatile var holdForegroundTask = false
    @Volatile var throwOnDetach = false
    @Volatile var worker: AgentScheduleWorker? = null
    @Volatile var thread: Thread? = null
    @Volatile var nativeOwner: AgentScheduleExecution.Engine? = null
    @Volatile var engine: FlutterEngine? = null
    @Volatile var jni: FlutterJNI? = null
    @Volatile var foreground: ListenableFuture<Void>? = null
    @Volatile var result: ListenableWorker.Result? = null
    @Volatile var interrupted = false
    @Volatile var destroys = 0
    @Volatile var destructionOnMain = false
    @Volatile var lateCompleteAccepted: Boolean? = null
    @Volatile var lateRegisterAccepted: Boolean? = null
    private var posts = 0
    private var pendingBoot: (() -> Unit)? = null
    private var pendingDestroy: (() -> Unit)? = null
    private var channel: MethodChannel? = null
    private val throwingPlugin = object : FlutterPlugin {
        override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {}
        override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
            if (throwOnDetach) throw IllegalStateException("synthetic_probe_detach_refusal")
        }
    }
    val dependencies = AgentScheduleWorker.Dependencies(
        admission = admission,
        entrypoint = "scheduleProbeHeadlessMain",
        createEngine = { context, originalJni ->
            val original = FlutterEngine(context, null, originalJni, null, false)
            if (holdConstruction) {
                engine = original
                jni = originalJni
                constructionHeld.countDown()
                check(releaseConstruction.await(5, TimeUnit.SECONDS)) { "probe_construction_hold_expired" }
            }
            original
        },
        postMain = { action ->
            synchronized(this) {
                posts++
                when {
                    posts == 1 && holdBoot -> { pendingBoot = action; bootHeld.countDown(); true }
                    posts == 2 && holdDestroy -> { pendingDestroy = action; destroyHeld.countDown(); true }
                    else -> main.post(action)
                }
            }
        },
        observe = object : AgentScheduleWorker.Observation() {
            override fun entered(worker: AgentScheduleWorker, thread: Thread) {
                this@ProbeReceipt.worker = worker
                this@ProbeReceipt.thread = thread
                entered.countDown()
            }
            override fun foregroundStarted(future: ListenableFuture<Void>) {
                foreground = future
                foregroundStarted.countDown()
            }
            override fun stopRequested() { stopped.countDown() }
            override fun nativeCreated(owner: AgentScheduleExecution.Engine, engine: FlutterEngine, jni: FlutterJNI) {
                check(Looper.myLooper() === Looper.getMainLooper())
                nativeOwner = owner
                this@ProbeReceipt.engine = engine
                this@ProbeReceipt.jni = jni
                if (throwOnDetach) engine.plugins.add(throwingPlugin)
                channel = MethodChannel(engine.dartExecutor.binaryMessenger, "com.marko.unboundchat/schedule_probe")
                channel!!.setMethodCallHandler { call, reply ->
                    when (call.method) {
                        "entered" -> { guestEntered.countDown(); reply.success(null) }
                        "lateCalls" -> {
                            lateCompleteAccepted = call.argument<Boolean>("complete")
                            lateRegisterAccepted = call.argument<Boolean>("register")
                            lateCalls.countDown()
                            reply.success(null)
                        }
                        "route" -> {
                            val method = checkNotNull(call.argument<String>("method"))
                            check(method in listOf("register", "unregister", "timeZone"))
                            check(routeReplies.offer(method to call.argument<String>("timeZone")))
                            reply.success(null)
                        }
                        else -> reply.notImplemented()
                    }
                }
                nativeCreated.countDown()
            }
            override fun beforeEntrypoint() {
                if (holdEntrypoint) {
                    entryHeld.countDown()
                    check(releaseEntry.await(5, TimeUnit.SECONDS)) { "probe_entry_hold_expired" }
                }
            }
            override fun beforeDestroy() {
                destroys++
                destructionOnMain = Looper.myLooper() === Looper.getMainLooper()
            }
            override fun retired(jni: FlutterJNI) {
                check(!jni.isAttached)
                channel?.setMethodCallHandler(null)
                channel = null
                retired.countDown()
            }
            override fun exited(result: ListenableWorker.Result, interrupted: Boolean) {
                this@ProbeReceipt.result = result
                this@ProbeReceipt.interrupted = interrupted
                exited.countDown()
            }
        },
    )
    fun releaseQueues() {
        val actions = synchronized(this) {
            val result = listOfNotNull(pendingBoot, pendingDestroy)
            pendingBoot = null; pendingDestroy = null
            result
        }
        actions.forEach { check(main.post(it)) }
        releaseConstruction.countDown()
        releaseEntry.countDown()
        releaseTask.countDown()
    }
    fun command(name: String) {
        check(name in listOf("finish", "lateCalls", "register", "unregister", "timeZone"))
        check(main.post { checkNotNull(channel).invokeMethod(name, null) })
    }
    fun repairOriginalPluginFailure() {
        check(Looper.myLooper() === Looper.getMainLooper())
        check(throwOnDetach)
        throwOnDetach = false
        checkNotNull(engine).plugins.remove(throwingPlugin.javaClass)
        checkNotNull(nativeOwner).destroy()
        check(checkNotNull(worker).execution.reconcileRetiredOwner())
    }
}
