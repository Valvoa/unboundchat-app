// SPDX-License-Identifier: MIT
package com.marko.unboundchat.schedule

import android.app.Notification
import com.marko.unboundchat.browser.BrowserActionRegistration
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.work.ForegroundInfo
import androidx.work.Worker
import androidx.work.WorkerParameters
import com.google.common.util.concurrent.ListenableFuture
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterJNI
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.GeneratedPluginRegistrant
import java.util.concurrent.TimeUnit

/** Wakes a fresh Dart isolate; only the SQLite ledger decides whether a fire runs. */
class AgentScheduleWorker internal constructor(
    context: Context,
    params: WorkerParameters,
    private val dependencies: Dependencies,
) : Worker(context, params) {
    constructor(context: Context, params: WorkerParameters) : this(context, params, Dependencies())

    companion object {
        const val CHANNEL = "com.marko.unboundchat/agent_schedule"
        private const val NOTIFICATION_CHANNEL = "agent_schedule_background"
        private const val NOTIFICATION_ID = 0x53001
    }

    /** Internal diagnostic dependencies; ordinary WorkManager uses the public constructor. */
    internal class Dependencies(
        val admission: AgentScheduleExecution.Admission = AgentScheduleExecution.schedulerAdmission,
        val postMain: ((() -> Unit) -> Boolean)? = null,
        val entrypoint: String = "agentScheduleHeadlessMain",
        val observe: Observation = Observation(),
        val createEngine: (Context, FlutterJNI) -> FlutterEngine = { context, jni ->
            // Own JNI before construction; registration is fenced below, not inside the constructor.
            FlutterEngine(context, null, jni, null, false)
        },
    )

    internal open class Observation {
        open fun entered(worker: AgentScheduleWorker, thread: Thread) {}
        open fun nativeCreated(owner: AgentScheduleExecution.Engine, engine: FlutterEngine, jni: FlutterJNI) {}
        open fun foregroundStarted(future: ListenableFuture<Void>) {}
        open fun stopRequested() {}
        open fun beforeEntrypoint() {}
        open fun beforeDestroy() {}
        open fun retired(jni: FlutterJNI) {}
        open fun exited(result: Result, interrupted: Boolean) {}
    }

    @Volatile private var nativeStartedAtMs = 0L
    private val main = Handler(Looper.getMainLooper())
    internal val execution = AgentScheduleExecution(
        postMain = { action -> dependencies.postMain?.invoke(action) ?: main.post(action) },
        createEngine = {
            // The wrapper is retained by execution before any native attach can begin.
            object : AgentScheduleExecution.Engine {
                private val jni = FlutterJNI()
                private var engine: FlutterEngine? = null
                private var channel: MethodChannel? = null
                private var destroyReturned = false
                private val methods = AgentScheduleChannel.methods(applicationContext) {
                    val dueAtMs = inputData.getLong("dueAtMs", 0L)
                    buildMap {
                        put("nativeStartedAtMs", nativeStartedAtMs)
                        if (dueAtMs > 0L) {
                            put("wakeDueAtMs", dueAtMs)
                            put("nativeLateByMs", maxOf(0L, nativeStartedAtMs - dueAtMs))
                        }
                    }
                }
                override fun start(dispatch: (() -> Unit) -> Boolean, complete: (Boolean) -> Unit) {
                    val created = dependencies.createEngine(applicationContext, jni)
                    engine = created
                    dependencies.observe.nativeCreated(this, created, jni)
                    // Registration and entrypoint must not be admitted by a stopped owner.
                    if (!dispatch {
                        GeneratedPluginRegistrant.registerWith(created)
                        BrowserActionRegistration.register(created)
                    }) return
                    dependencies.observe.beforeEntrypoint()
                    dispatch {
                        channel = MethodChannel(created.dartExecutor.binaryMessenger, CHANNEL)
                        channel!!.setMethodCallHandler { call, reply ->
                            val accepted = dispatch {
                                when (call.method) {
                                    "complete" -> {
                                        reply.success(null)
                                        complete(call.argument<Boolean>("success") == true)
                                    }
                                    else -> methods.handle(call, reply)
                                }
                            }
                            if (!accepted) reply.error("schedule_stopped", null, null)
                        }
                        val bundle = FlutterInjector.instance().flutterLoader().findAppBundlePath()
                        created.dartExecutor.executeDartEntrypoint(
                            DartExecutor.DartEntrypoint(bundle, dependencies.entrypoint),
                        )
                    }
                }
                override fun destroy() {
                    check(Looper.myLooper() === Looper.getMainLooper())
                    dependencies.observe.beforeDestroy()
                    channel?.setMethodCallHandler(null)
                    channel = null
                    val original = engine
                    if (original == null) {
                        // A constructor may throw after attaching the owned JNI. Do not guess cleanup.
                        check(!jni.isAttached) { "schedule_constructor_cleanup_unproved" }
                    } else {
                        original.destroy()
                        check(!jni.isAttached) { "schedule_native_retirement_unproved" }
                    }
                    destroyReturned = true
                    dependencies.observe.retired(jni)
                }
                override fun isRetired(): Boolean = destroyReturned && !jni.isAttached
            }
        },
        reportFailure = { Log.e("AgentScheduleWorker", it) },
        admission = dependencies.admission,
    )

    override fun onStopped() {
        execution.stop()
        dependencies.observe.stopRequested()
        super.onStopped()
    }

    override fun doWork(): Result {
        nativeStartedAtMs = System.currentTimeMillis()
        dependencies.observe.entered(this, Thread.currentThread())
        if (isStopped) execution.stop()
        var interrupted = false
        var succeeded = false
        var foreground: ListenableFuture<Void>? = null
        try {
            if (!isStopped) {
                val manager = applicationContext.getSystemService(Context.NOTIFICATION_SERVICE)
                    as NotificationManager
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    manager.createNotificationChannel(NotificationChannel(
                        NOTIFICATION_CHANNEL,
                        applicationContext.applicationInfo.loadLabel(applicationContext.packageManager),
                        NotificationManager.IMPORTANCE_LOW,
                    ))
                }
                val label = applicationContext.applicationInfo.loadLabel(applicationContext.packageManager)
                val notification: Notification = NotificationCompat.Builder(applicationContext, NOTIFICATION_CHANNEL)
                    .setSmallIcon(applicationContext.applicationInfo.icon)
                    .setContentTitle(label)
                    .setContentText(label)
                    .setOngoing(true)
                    .build()
                val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    ForegroundInfo(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
                } else {
                    ForegroundInfo(NOTIFICATION_ID, notification)
                }
                foreground = setForegroundAsync(info)
                dependencies.observe.foregroundStarted(foreground)
                foreground.get() // Real setup must join before native engine admission.
                if (isStopped) execution.stop()
                execution.start()
                succeeded = execution.awaitResult(10, TimeUnit.MINUTES)
            }
        } catch (_: InterruptedException) {
            interrupted = true
            execution.stop()
            Log.w("AgentScheduleWorker", "worker_wait_interrupted")
        } catch (_: Exception) {
            execution.stop()
            Log.e("AgentScheduleWorker", "worker_failed")
        } finally {
            execution.requestTeardown()
            // Interrupted waits retain the ORIGINAL foreground future; no cancellation shortcut.
            val original = foreground
            if (original != null) {
                var joined = false
                while (!joined) {
                    try {
                        original.get()
                        joined = true
                    } catch (_: InterruptedException) {
                        interrupted = true
                    } catch (_: Exception) {
                        succeeded = false
                        joined = true
                        Log.e("AgentScheduleWorker", "worker_foreground_failed")
                    }
                }
            }
            try {
                execution.awaitCleanup()
            } catch (_: Exception) {
                succeeded = false
                Log.e("AgentScheduleWorker", "worker_cleanup_failed")
            } finally {
                if (interrupted) Thread.currentThread().interrupt()
            }
        }
        val result = if (succeeded && execution.wasSuccessful() && !isStopped) Result.success()
            else Result.failure()
        dependencies.observe.exited(result, Thread.currentThread().isInterrupted)
        return result
    }
}
