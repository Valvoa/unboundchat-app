// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.Context
import androidx.work.Worker
import androidx.work.WorkerParameters

/** Reconstruct identities only from authenticated CE context after the first unlock. */
class HermesDirectBootRecoveryWorker(context: Context, parameters: WorkerParameters) : Worker(context, parameters) {
    private var engine: HermesE2ePreviewEngine? = null

    override fun doWork(): Result {
        if (!HermesDirectBoot.unlocked(applicationContext)) return Result.retry()
        HermesWakeDiagnostics.recordDirectBoot(applicationContext, "direct_boot_recovery_started")
        try {
            val state = HermesPreviewScheduler.store(applicationContext)
            val authority = state.recoveryAuthority()
            var failed = false
            for (gateway in authority?.routes.orEmpty()) {
                if (isStopped) return Result.retry()
                val signal = HermesSignal(HermesSignalKind.WAKE, "unbound_relay_event",
                    gateway, "e2e", "unlock", 0, e2e = true)
                val captured = requireNotNull(authority)
                val reader = HermesE2ePreviewEngine(applicationContext)
                engine = reader
                reader.fetch(HermesPreviewJob(signal, captured.generation, System.currentTimeMillis()), captured.account, recovery = true)
                if (reader.lastOutcome !in setOf("shown", "http_204")) {
                    HermesWakeDiagnostics.recordDirectBoot(applicationContext,
                        HermesDirectBootPolicy.recoveryReason(reader.lastOutcome))
                    failed = true
                    continue
                }
                publishHermesRecovery(state, captured, reader.recovered,
                    stopped = { isStopped }, foreground = HermesAppVisibility::isForeground,
                    cancelWake = { HermesPreviewNotifier(applicationContext).cancelRecoveredWake(it) },
                    generic = { candidate, hint ->
                        HermesGenericNotification(applicationContext).show(candidate, tapSignal = hint)
                    },
                    notifier = { HermesPreviewNotifier(applicationContext) })
            }
            if (failed) return Result.retry()
            if (!HermesDirectBoot.recovered(applicationContext)) return Result.retry()
            HermesWakeDiagnostics.recordDirectBoot(applicationContext, "direct_boot_recovery_ok")
            return Result.success()
        } catch (error: Exception) {
            HermesWakeDiagnostics.recordDirectBoot(applicationContext, "direct_boot_recovery_failed")
            return Result.retry()
        } finally { engine?.cancel(); engine = null }
    }

    override fun onStopped() { engine?.cancel() }
}

internal fun publishHermesRecovery(
    state: HermesPreviewStore,
    authority: HermesRecoveryAuthority,
    recovered: List<HermesRecoveredPreview>,
    stopped: () -> Boolean,
    foreground: () -> Boolean,
    cancelWake: (HermesSignal) -> Unit,
    generic: (HermesSignal, HermesSignal) -> Unit,
    notifier: () -> HermesPreviewNotifications,
) = synchronized(HermesPreviewPolicy.lock) {
    if (stopped() || !state.allowsRecovery(authority)) return@synchronized
    for ((candidate, preview, hint) in recovered.sortedBy { it.signal.cursor }) {
        // Late delivery of the original hint must not create a second alert.
        state.receive(hint)
        cancelWake(hint)
        if (!state.receive(candidate) || foreground()) continue
        generic(candidate, hint)
        HermesPreviewDelivery.publish(candidate, preview, { state.allowsLocal(candidate, authority.generation) }, notifier())
    }
}
