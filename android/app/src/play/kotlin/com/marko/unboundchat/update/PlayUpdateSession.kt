// SPDX-License-Identifier: MIT
package com.marko.unboundchat.update

import com.google.android.play.core.appupdate.AppUpdateInfo
import com.google.android.play.core.appupdate.AppUpdateOptions
import com.google.android.play.core.install.model.AppUpdateType
import com.google.android.play.core.install.model.InstallStatus
import com.google.android.play.core.install.model.UpdateAvailability
import java.util.UUID

internal enum class Phase(val wire: String) {
    CONSENT("consentPending"), DOWNLOADING("downloading"), IMMEDIATE("immediate"),
    DOWNLOADED("downloaded"), COMPLETING("completing"), INSTALLING("installing"),
    INSTALLED("installed"), DECLINED("declined"), FAILED("failed");

    val terminal get() = this == INSTALLED || this == DECLINED || this == FAILED
}

internal class PlayUpdateSession<Host : Any>(
    private val sdk: Sdk<Host>,
    private val now: () -> Long,
    private val installedCode: () -> Long?,
) {
    interface Sdk<Host> {
        fun read(reply: (AppUpdateInfo?) -> Unit)
        fun allowed(info: AppUpdateInfo, options: AppUpdateOptions): Boolean
        fun start(host: Host, info: AppUpdateInfo, options: AppUpdateOptions, reply: (Phase) -> Unit)
        fun complete(reply: (Boolean) -> Unit)
    }

    data class Work(
        val id: String,
        val immediate: Boolean,
        val code: Int,
        val phase: Phase,
        val lastStatus: Int,
        val completionAttempt: Int = 0,
        val completionFailed: Boolean = false,
    ) {
        fun wire() = mapOf(
            "id" to id, "immediate" to immediate, "versionCode" to code, "phase" to phase.wire,
            "completionAttempt" to completionAttempt, "completionFailed" to completionFailed,
        )
    }

    data class Reconciliation(val fresh: Boolean, val operation: Work?) {
        fun wire() = mapOf(
            "status" to if (fresh) "ok" else "unavailable",
            "operation" to operation?.wire(),
        )
    }

    private data class Selection(val id: String, val info: AppUpdateInfo, val epoch: Long, val until: Long)
    private var selection: Selection? = null
    private var epoch = 0L
    private var resumed: Host? = null
    private var latestRead = 0L
    private var latestSelection = 0L
    private var revision = 0L
    private var attemptedEpoch = -1L
    private var flow = 0L
    private var work: Work? = null
    private var observer: ((Work) -> Unit)? = null

    fun resume(host: Host) {
        if (resumed === host) return
        resumed = host
        epoch++
    }

    fun pause(host: Host) {
        if (resumed !== host) return
        resumed = null
        selection = null
    }

    fun check(host: Host, live: () -> Boolean, reply: (Map<String, Any?>?) -> Unit) {
        if (resumed !== host) { reply(null); return }
        val requestedSelection = ++latestSelection
        selection = null
        read(host, live) { info ->
            if (info == null) { reply(null); return@read }
            val availability = info.updateAvailability()
            val current = work?.takeIf { !it.phase.terminal || it.code == info.availableVersionCode() }
            val eligible = availability == UpdateAvailability.UPDATE_AVAILABLE &&
                current?.phase?.terminal != false && current?.phase != Phase.INSTALLED
            val lease = if (eligible && requestedSelection == latestSelection) select(info) else null
            reply(mapOf(
                "available" to (availability == UpdateAvailability.UPDATE_AVAILABLE),
                "inProgress" to (availability == UpdateAvailability.DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS),
                "availabilityKnown" to (availability != UpdateAvailability.UNKNOWN),
                "flexibleAllowed" to sdk.allowed(info, options(false)),
                "immediateAllowed" to sdk.allowed(info, options(true)),
                "downloaded" to (current?.phase == Phase.DOWNLOADED),
                "operationStatusKnown" to statusKnown(info, current),
                "versionCode" to info.availableVersionCode().takeIf { it > 0 },
                "priority" to info.updatePriority(),
                "lease" to lease,
                "operation" to current?.wire(),
            ))
        }
    }

    fun launch(host: Host, lease: String, immediate: Boolean, reply: (Work?) -> Unit) {
        if (resumed !== host) { reply(null); return }
        val selected = selection?.takeIf { it.id == lease }
        if (selected != null) selection = null
        val options = options(immediate)
        if (selected == null || selected.epoch != epoch ||
            selected.until <= now() || work?.phase?.terminal == false ||
            !sdk.allowed(selected.info, options)) {
            reply(null)
            return
        }
        val operation = Work(
            id(), immediate, selected.info.availableVersionCode(), Phase.CONSENT, selected.info.installStatus(),
        )
        settle(operation)
        start(host, operation, selected.info, options, reply)
    }

    fun reconcile(host: Host, continuation: String?, live: () -> Boolean, reply: (Reconciliation) -> Unit) {
        val current = work
        if (continuation == null) {
            read(host, live, requireCurrent = true) { info ->
                val latest = work
                reply(Reconciliation(statusKnown(info, latest), latest))
            }
            return
        }
        if (resumed !== host || current?.id != continuation || !current.immediate ||
            current.phase !in setOf(Phase.CONSENT, Phase.IMMEDIATE)) {
            reply(Reconciliation(false, current))
            return
        }
        if (attemptedEpoch == epoch) {
            reply(Reconciliation(true, current))
            return
        }
        val expectedEpoch = epoch
        read(host, live, requireCurrent = true) { info ->
            val latest = work
            val attached = resumed
            val options = options(true)
            if (info == null || latest?.id != continuation ||
                latest.phase !in setOf(Phase.CONSENT, Phase.IMMEDIATE) ||
                attached == null || epoch != expectedEpoch || attemptedEpoch == epoch ||
                (latest.code > 0 && info.availableVersionCode() != latest.code) ||
                info.updateAvailability() != UpdateAvailability.DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS ||
                !sdk.allowed(info, options)) {
                reply(Reconciliation(statusKnown(info, latest), latest))
            } else {
                start(attached, latest, info, options) {}
                reply(Reconciliation(true, work))
            }
        }
    }

    private fun statusKnown(info: AppUpdateInfo?, current: Work?): Boolean {
        if (info == null) return false
        if (current?.phase == Phase.INSTALLED) return true
        if (current == null || current.phase.terminal) {
            return info.updateAvailability() != UpdateAvailability.UNKNOWN ||
                statusPhase(info.installStatus()) != null
        }
        if (current.phase == Phase.DOWNLOADED) {
            return current.code > 0 && info.availableVersionCode() == current.code &&
                info.installStatus() == InstallStatus.DOWNLOADED
        }
        return current.code == info.availableVersionCode() &&
            (statusPhase(info.installStatus()) != null ||
                info.updateAvailability() == UpdateAvailability.DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS)
    }

    fun restart(host: Host, operation: String, live: () -> Boolean, reply: (Work?) -> Unit) {
        val expectedEpoch = epoch
        read(host, live, requireCurrent = true) { info ->
            val current = work
            if (info == null || resumed == null || epoch != expectedEpoch) {
                reply(null)
                return@read
            }
            if (info.installStatus() != InstallStatus.DOWNLOADED ||
                current?.id != operation || current.phase != Phase.DOWNLOADED ||
                current.lastStatus != InstallStatus.DOWNLOADED || current.code <= 0 ||
                info.availableVersionCode() != current.code) {
                reply(null)
                return@read
            }
            val attempt = current.completionAttempt + 1
            settle(current.copy(phase = Phase.COMPLETING, completionAttempt = attempt, completionFailed = false))
            sdk.complete { success ->
                val latest = work
                if (latest?.id == operation && latest.completionAttempt == attempt && latest.phase == Phase.COMPLETING) {
                    settle(latest.copy(
                        phase = if (success) Phase.INSTALLING else Phase.FAILED,
                        completionFailed = !success,
                    ))
                }
                reply(work?.takeIf { it.id == operation })
            }
        }
    }

    fun observe(operation: String, reply: (Work?) -> Unit): () -> Unit {
        val current = work
        if (current?.id != operation || current.phase != Phase.DOWNLOADING) {
            reply(current)
            return {}
        }
        val watch: (Work) -> Unit = { reply(it) }
        observer = watch
        return { if (observer === watch) observer = null }
    }

    fun installStatus(status: Int) {
        val current = work ?: return
        val phase = statusPhase(status) ?: return
        applyStatus(current, phase, status, event = true)
    }

    private fun read(
        host: Host,
        live: () -> Boolean,
        requireCurrent: Boolean = false,
        reply: (AppUpdateInfo?) -> Unit,
    ) {
        if (resumed !== host) { reply(null); return }
        val read = ++latestRead
        val expectedEpoch = epoch
        val expectedRevision = revision
        sdk.read { info ->
            if (!live()) return@read
            val current = read == latestRead && revision == expectedRevision
            if (resumed !== host || epoch != expectedEpoch || (requireCurrent && !current)) {
                reply(null)
            } else {
                if (current) {
                    retireInstalledWork()
                    if (info != null) record(info)
                }
                reply(info)
            }
        }
    }

    private fun retireInstalledWork() {
        val current = work ?: return
        if (current.phase != Phase.INSTALLED && current.code > 0 &&
            (installedCode() ?: return) >= current.code.toLong()) {
            settle(current.copy(phase = Phase.INSTALLED, lastStatus = InstallStatus.INSTALLED))
        }
    }

    private fun record(info: AppUpdateInfo) {
        val status = info.installStatus()
        val immediate = info.updateAvailability() == UpdateAvailability.DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS
        val observed = statusPhase(status)
        val phase = if (immediate && (observed == null || observed == Phase.DOWNLOADING)) {
            Phase.IMMEDIATE
        } else {
            observed ?: return
        }
        val code = info.availableVersionCode()
        val current = work
        val replacementDownload = current != null && phase == Phase.DOWNLOADED &&
            code > 0 && current.code != code &&
            (current.phase == Phase.DOWNLOADED ||
                (current.code <= 0 && current.phase in setOf(Phase.CONSENT, Phase.DOWNLOADING)))
        if (current == null || (current.phase.terminal && current.code != code) || replacementDownload) {
            if (!phase.terminal) settle(Work(id(), immediate, code, phase, status))
        } else if (current.code == code) {
            applyStatus(current, phase, status)
        }
    }

    private fun applyStatus(current: Work, phase: Phase, status: Int, event: Boolean = false) {
        if (current.phase == Phase.INSTALLED || current.phase == Phase.DECLINED) return
        if (current.phase == phase && current.lastStatus == status) return
        if (current.phase == Phase.FAILED && phase != Phase.INSTALLED &&
            (event || phase != Phase.DOWNLOADED)) return
        if (current.phase == Phase.COMPLETING && phase != Phase.INSTALLED) return
        if (current.phase == Phase.INSTALLING && phase !in setOf(Phase.INSTALLED, Phase.FAILED)) return
        if (current.phase == Phase.DOWNLOADED && phase in setOf(Phase.DOWNLOADING, Phase.IMMEDIATE)) return
        if (phase == Phase.DOWNLOADING && current.immediate) return
        settle(current.copy(
            phase = phase,
            lastStatus = status,
            completionFailed = current.completionFailed ||
                (current.phase == Phase.INSTALLING && phase == Phase.FAILED),
        ))
    }

    private fun start(host: Host, operation: Work, info: AppUpdateInfo, options: AppUpdateOptions, reply: (Work?) -> Unit) {
        attemptedEpoch = epoch
        val attempt = ++flow
        sdk.start(host, info, options) { phase ->
            val current = work
            if (current?.id == operation.id && flow == attempt &&
                current.phase in setOf(Phase.CONSENT, Phase.IMMEDIATE)) {
                settle(current.copy(phase = phase))
            }
            reply(work?.takeIf { it.id == operation.id })
        }
    }

    private fun settle(next: Work) {
        work = next
        revision++
        if (next.phase != Phase.DOWNLOADING) {
            val watch = observer
            observer = null
            watch?.invoke(next)
        }
    }

    private fun select(info: AppUpdateInfo): String {
        val token = id()
        selection = Selection(token, info, epoch, now() + 15 * 60_000)
        return token
    }

    private fun id() = UUID.randomUUID().toString()
    private fun options(immediate: Boolean) = AppUpdateOptions.defaultOptions(
        if (immediate) AppUpdateType.IMMEDIATE else AppUpdateType.FLEXIBLE,
    )

    private fun statusPhase(status: Int) = when (status) {
        InstallStatus.PENDING, InstallStatus.DOWNLOADING -> Phase.DOWNLOADING
        InstallStatus.DOWNLOADED -> Phase.DOWNLOADED
        InstallStatus.INSTALLING -> Phase.INSTALLING
        InstallStatus.INSTALLED -> Phase.INSTALLED
        InstallStatus.CANCELED, InstallStatus.FAILED -> Phase.FAILED
        else -> null
    }
}
