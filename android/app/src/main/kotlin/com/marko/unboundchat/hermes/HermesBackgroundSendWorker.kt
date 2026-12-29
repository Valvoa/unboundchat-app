// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.app.Application
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.UserManager
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import com.marko.unboundchat.StreamingEngineHolder
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Registration is joined BEFORE Dart may commit its outbox transaction. */
internal class HermesBackgroundSendChannel(context: Context, messenger: BinaryMessenger) {
    companion object {
        const val CHANNEL = "com.marko.unboundchat/hermes_background_send"
        private const val WORK = "hermes_durable_outbound"
        private val registration = Executors.newSingleThreadExecutor()
    }
    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())
    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "schedule") result.notImplemented()
            else registration.execute {
                try {
                    val request = OneTimeWorkRequestBuilder<HermesBackgroundSendWorker>()
                        .setConstraints(Constraints.Builder()
                            .setRequiredNetworkType(NetworkType.CONNECTED).build())
                        .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
                        .build()
                    // APPEND keeps an acceptance arriving at worker completion
                    // from losing its wake. Failed predecessors cannot poison it.
                    WorkManager.getInstance(context).enqueueUniqueWork(
                        WORK, ExistingWorkPolicy.APPEND_OR_REPLACE, request,
                    ).result.get()
                    main.post { result.success(null) }
                } catch (error: Exception) {
                    HermesWakeDiagnostics.record(context, "outbox_schedule_failed")
                    main.post { result.error("hermes_background_send_failed", null, null) }
                }
            }
        }
    }
    fun dispose() = channel.setMethodCallHandler(null)
}

/** Borrows the app's single engine, including after a killed process. No second
 * database/protocol writer, auth refresh owner, notification or Activity. */
class HermesBackgroundSendWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    override fun doWork(): Result {
        if (!applicationContext.getSystemService(UserManager::class.java).isUserUnlocked) {
            HermesWakeDiagnostics.record(applicationContext, "outbox_device_locked")
            return Result.retry()
        }
        HermesWakeDiagnostics.record(applicationContext, "outbox_worker_started")
        val done = CountDownLatch(1)
        var settled = false
        Handler(Looper.getMainLooper()).post {
            try {
                StreamingEngineHolder.beforeBackgroundSend(applicationContext as Application) { holder ->
                    holder.drainBackgroundSend { result ->
                        settled = result
                        done.countDown()
                    }
                }
            } catch (error: RuntimeException) {
                HermesWakeDiagnostics.record(applicationContext, "outbox_engine_failed")
                done.countDown()
            }
        }
        return try {
            if (!done.await(3, TimeUnit.MINUTES)) {
                // A timed-out reply is unknown. The holder retains the engine
                // until that original call settles; a retry joins it in Dart.
                HermesWakeDiagnostics.record(applicationContext, "outbox_worker_timed_out")
                Result.retry()
            } else if (settled) {
                HermesWakeDiagnostics.record(applicationContext, "outbox_worker_ok")
                Result.success()
            } else {
                HermesWakeDiagnostics.record(applicationContext, "outbox_worker_retry")
                Result.retry()
            }
        } catch (error: InterruptedException) {
            Thread.currentThread().interrupt()
            HermesWakeDiagnostics.record(applicationContext, "outbox_worker_interrupted")
            Result.retry()
        }
    }
}
