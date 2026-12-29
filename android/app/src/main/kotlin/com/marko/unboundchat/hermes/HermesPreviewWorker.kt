// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.Context
import androidx.work.Worker
import androidx.work.WorkerParameters

class HermesPreviewWorker(context: Context, parameters: WorkerParameters) : Worker(context, parameters) {
    private val e2e = HermesE2ePreviewEngine(context.applicationContext)
    private val transport = HermesPreviewHttpClient()
    private val runner = HermesPreviewRunner(HermesPreviewScheduler.store(context), transport,
        HermesPreviewNotifier(context)) { System.currentTimeMillis() }

    override fun doWork(): Result {
        val state = HermesPreviewScheduler.store(applicationContext)
        val generation = inputData.getString("generation") ?: run {
            state.record("stale_work", now = System.currentTimeMillis()); return Result.success()
        }
        val receivedAt = inputData.getLong("receivedAt", -1L)
        val capturedE2e = inputData.keyValueMap["e2e_v1"]
        if (capturedE2e != null && capturedE2e !is Boolean) {
            state.record("stale_work", now = System.currentTimeMillis()); return Result.success()
        }
        val fields = mutableMapOf<String, String>()
        for ((key, value) in inputData.keyValueMap) {
            if (key == "generation" || key == "receivedAt" || key == "e2e_v1") continue
            val text = value as? String ?: run {
                state.record("stale_work", now = System.currentTimeMillis()); return Result.success()
            }
            fields[key] = text
        }
        val signal = HermesSignalParser.parseData(fields) ?: run {
            state.record("stale_work", now = System.currentTimeMillis()); return Result.success()
        }
        val job = HermesPreviewJob(signal.copy(e2e = capturedE2e == true), generation, receivedAt)
        if (!isStopped && (state.isE2e(signal.gatewayId) || job.signal.e2e)) {
            runner.runE2e(job, { state.allowsE2e(job) }, { e2e.lastOutcome }) { e2e.fetch(job, state.e2eAccount()) }
        } else if (!isStopped) runner.run(job)
        else state.record("stale_work", now = System.currentTimeMillis())
        if (runner.lastOutcome == "publication_pending") return Result.failure()
        return if (!isStopped && HermesPreviewRetry.shouldRetry(
                runner.lastOutcome, runAttemptCount, receivedAt, System.currentTimeMillis())) {
            Result.retry()
        } else Result.success()
    }

    override fun onStopped() { e2e.cancel(); runner.cancel() }
}
