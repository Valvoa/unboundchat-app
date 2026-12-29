// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.Context
import android.os.Build
import androidx.work.Data
import androidx.work.Constraints
import androidx.work.NetworkType
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequest
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkManager
import androidx.work.BackoffPolicy
import java.util.concurrent.TimeUnit

internal object HermesPreviewScheduler {
    const val WORK_TAG = "hermes_notification_preview"
    private const val E2E_WORK_TAG = "hermes_e2e_notification_preview"
    private var store: HermesPreviewStore? = null
    fun store(context: Context): HermesPreviewStore = synchronized(HermesPreviewPolicy.lock) {
        store ?: HermesPreviewStore(context.applicationContext).also { store = it }
    }

    fun received(context: Context, signal: HermesSignal, highPriority: Boolean, generic: () -> Unit) {
        val receivedAt = System.currentTimeMillis()
        synchronized(HermesPreviewPolicy.lock) {
            val state = store(context)
            HermesPreviewDelivery.deliver(signal, state::receive, {
                HermesPreviewNotifier.cancelPending(signal)
                generic()
            }) {
                if (HermesAppVisibility.isForeground()) {
                    state.record("app_foreground", now = receivedAt)
                    return@deliver
                }
                val job = state.job(signal, receivedAt) ?: return@deliver
                val data = Data.Builder().putString("generation", job.generation)
                    .putLong("receivedAt", job.receivedAt)
                for ((key, value) in signal.dataFields()) data.putString(key, value)
                if (job.signal.e2e) data.putBoolean("e2e_v1", true)
                val work = OneTimeWorkRequest.Builder(HermesPreviewWorker::class.java)
                    .setInputData(data.build()).addTag(WORK_TAG)
                    // A durable 60-second minimum covers every capped Retry-After value.
                    .setBackoffCriteria(BackoffPolicy.LINEAR, HermesPreviewRetry.BACKOFF_SECONDS, TimeUnit.SECONDS)
                    // WorkManager 2.10.2 permits network constraints on expedited work.
                    .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                if (state.isE2e(signal.gatewayId)) work.addTag(E2E_WORK_TAG)
                // On older Android expedited work can start a foreground service.
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && highPriority) {
                    work.setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
                }
                try {
                    WorkManager.getInstance(context).enqueueUniqueWork(notificationTagFor(signal),
                        ExistingWorkPolicy.REPLACE, work.build())
                } catch (error: RuntimeException) {
                    android.util.Log.w("HermesPreview", "preview.schedule.failed")
                    state.record("schedule_failed", now = System.currentTimeMillis())
                }
            }
        }
    }

    fun e2eContextChanged(context: Context, account: String?, gateways: List<String>, enabled: Boolean): Boolean =
        synchronized(HermesPreviewPolicy.lock) {
            val state = store(context)
            if (state.matchesE2eContext(account, gateways, enabled)) return true
            val previous = state.e2eGateways()
            val saved = state.setE2eContext(account, gateways, enabled)
            try {
                WorkManager.getInstance(context).cancelAllWorkByTag(E2E_WORK_TAG)
            } catch (error: RuntimeException) {
                android.util.Log.w("HermesPreview", "preview.cancel.failed")
            }
            val cleared = HermesPreviewNotifier(context).downgradeGateways(previous + gateways)
            saved && cleared
        }

    fun privacyChanged(context: Context, mutation: (HermesPreviewStore) -> Boolean): Boolean =
        synchronized(HermesPreviewPolicy.lock) {
            HermesPreviewNotifier.clearPending()
            val saved = mutation(store(context))
            // Even a failed durable write must remove private content from current alerts.
            try {
                WorkManager.getInstance(context).cancelAllWorkByTag(WORK_TAG)
            } catch (error: RuntimeException) {
                android.util.Log.w("HermesPreview", "preview.cancel.failed")
            }
            val cleared = HermesPreviewNotifier(context).downgradeAll()
            saved && cleared
        }
}
