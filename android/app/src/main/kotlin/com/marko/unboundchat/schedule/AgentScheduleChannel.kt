// SPDX-License-Identifier: MIT
package com.marko.unboundchat.schedule

import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.os.PowerManager
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.workDataOf
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.TimeZone
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** One scheduling protocol shared by foreground and headless engines. */
class AgentScheduleChannel(private val context: Context, engine: FlutterEngine) {
    companion object {
        private const val UNIQUE_WORK = "unboundchat_agent_schedule_v2"
        private const val WAKE_TAG = "unboundchat_agent_schedule_due"
        private val registrationIo = Executors.newSingleThreadExecutor()

        internal fun methods(
            context: Context,
            wakeContext: () -> Map<String, Any> = { emptyMap() },
        ): AgentScheduleMethods {
            var initialDelayMs = 0L
            return AgentScheduleMethods(
                dispatch = { action -> registrationIo.execute { action() } },
                register = { dueAtMs ->
                    val manager = WorkManager.getInstance(context)
                    // The periodic worker is recovery only. It cannot meet a
                    // five-minute deadline: Android's minimum is 15 minutes.
                    manager.enqueueUniquePeriodicWork(
                        UNIQUE_WORK,
                        ExistingPeriodicWorkPolicy.KEEP,
                        PeriodicWorkRequestBuilder<AgentScheduleWorker>(
                            15, TimeUnit.MINUTES,
                        ).build(),
                    ).result.get()
                    val name = dueAtMs?.let { "${WAKE_TAG}_$it" }
                    initialDelayMs = dueAtMs?.let {
                        maxOf(0L, it - System.currentTimeMillis())
                    } ?: 0L
                    if (name != null) {
                        val request = OneTimeWorkRequestBuilder<AgentScheduleWorker>()
                            .setInitialDelay(initialDelayMs, TimeUnit.MILLISECONDS)
                            .setInputData(workDataOf("dueAtMs" to dueAtMs))
                            .addTag(WAKE_TAG)
                            .addTag(name)
                            .build()
                        // Re-registering the same deadline must not reset its
                        // delay or stop an engine already executing that wake.
                        manager.enqueueUniqueWork(
                            name, ExistingWorkPolicy.KEEP, request,
                        ).result.get()
                    }
                    cancelQueuedWakes(manager, keep = name)
                },
                unregister = {
                    val manager = WorkManager.getInstance(context)
                    manager.cancelUniqueWork(UNIQUE_WORK).result.get()
                    cancelQueuedWakes(manager, keep = null)
                    initialDelayMs = 0L
                },
                timeZone = { TimeZone.getDefault().id },
                wakeState = {
                    val power = context.getSystemService(PowerManager::class.java)
                    val activity = context.getSystemService(ActivityManager::class.java)
                    buildMap {
                        putAll(wakeContext())
                        put("initialDelayMs", initialDelayMs)
                        put("deviceIdle", power?.isDeviceIdleMode == true)
                        put("powerSave", power?.isPowerSaveMode == true)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                            put("backgroundRestricted", activity?.isBackgroundRestricted == true)
                        }
                    }
                },
            )
        }

        private fun cancelQueuedWakes(manager: WorkManager, keep: String?) {
            for (work in manager.getWorkInfosByTag(WAKE_TAG).get()) {
                if (keep != null && work.tags.contains(keep)) continue
                // A running wake owns its Dart turn and cleanup. Only its
                // original worker may stop it; changing another due time cannot.
                if (work.state == WorkInfo.State.ENQUEUED ||
                    work.state == WorkInfo.State.BLOCKED) {
                    manager.cancelWorkById(work.id).result.get()
                }
            }
        }
    }

    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger,
        AgentScheduleWorker.CHANNEL)
    private val methods = methods(context)

    init {
        channel.setMethodCallHandler(methods::handle)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }
}
