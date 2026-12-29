// SPDX-License-Identifier: MIT
package com.marko.unboundchat.update

import com.google.android.play.core.appupdate.AppUpdateInfo
import com.google.android.play.core.appupdate.AppUpdateOptions
import com.google.android.play.core.install.model.AppUpdateType
import com.google.android.play.core.install.model.InstallStatus
import com.google.android.play.core.install.model.UpdateAvailability
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.FlutterException
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import java.nio.ByteBuffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

class PlayUpdateSessionTest {
    private val host = Any()
    private val sdk = FakeSdk()
    private var now = 0L
    private var installedCode: Long? = null
    private val session = PlayUpdateSession(sdk, { now }, { installedCode })

    @Test
    fun late_read_cannot_change_actual_sdk_consent_argument_or_reuse_lease() {
        session.resume(host)
        val old = info(2)
        val fresh = info(3)
        var lease = ""
        session.check(host, { true }) {}
        session.check(host, { true }) { lease = it!!["lease"] as String }
        sdk.reads[1](fresh)
        sdk.reads[0](old)

        session.launch(host, lease, immediate = true) {}
        val start = sdk.starts.single()
        assertSame(fresh, start.info)
        assertEquals(AppUpdateType.IMMEDIATE, start.options.appUpdateType())
        start.reply(Phase.DECLINED)

        session.launch(host, lease, immediate = true) { assertNull(it) }
        session.launch(host, "foreign", immediate = false) { assertNull(it) }
        assertEquals(1, sdk.starts.size)
        session.launch(host, select(host, fresh), immediate = false) {}
        assertEquals(AppUpdateType.FLEXIBLE, sdk.starts.last().options.appUpdateType())
        assertSame(fresh, sdk.starts.last().info)
    }

    @Test
    fun expiredSelectionCannotStartConsent() {
        session.resume(host)
        val old = select(host)
        now += 15 * 60_000
        session.launch(host, old, immediate = false) { assertNull(it) }
        assertEquals(0, sdk.starts.size)
        session.launch(host, select(host), immediate = false) {}
        assertEquals(1, sdk.starts.size)
    }

    @Test
    fun detachedAndPausedHostsStartNothing() {
        session.resume(host)
        val lease = select(host)
        session.pause(host)
        session.launch(host, lease, immediate = true) { assertNull(it) }
        val replacement = Any()
        session.resume(replacement)
        val fresh = select(replacement)
        session.launch(host, fresh, immediate = true) { assertNull(it) }
        assertEquals(0, sdk.starts.size)
        session.launch(replacement, select(replacement), immediate = true) {}
        assertEquals(1, sdk.starts.size)
    }

    @Test
    fun ordinaryResumeAfterIdleLookupDoesNotQueryPlay() {
        session.resume(host)
        select(host)
        assertEquals(1, sdk.reads.size)
        session.pause(host)
        session.resume(host)
        session.resume(host)
        assertEquals(1, sdk.reads.size)
    }

    @Test
    fun sameHostReturnContinuesTheOperationWhileTheFirstReplyIsHeld() {
        session.resume(host)
        val initial = info(2)
        session.launch(host, select(host, initial), immediate = true) {}
        session.pause(host)
        session.resume(host)
        val continuing = info(
            2, status = InstallStatus.DOWNLOADING,
            availability = UpdateAvailability.DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS,
        )
        val work = sample(host, continuing)!!
        session.reconcile(host, work.id, { true }) {}
        sdk.reads.last()(continuing)
        session.resume(host)
        session.reconcile(host, work.id, { true }) {}
        assertEquals(2, sdk.starts.size)
        assertSame(continuing, sdk.starts.last().info)
        assertEquals(AppUpdateType.IMMEDIATE, sdk.starts.last().options.appUpdateType())
        sdk.starts.first().reply(Phase.DECLINED)
        assertEquals(Phase.IMMEDIATE, sample(host, continuing)!!.phase)
        sdk.starts.last().reply(Phase.DECLINED)
        session.launch(host, select(host), immediate = true) {}
        assertEquals(3, sdk.starts.size)
    }

    @Test
    fun lateSuccessAfterReplacementFencesDownloadedSamples() {
        assertRestartSettlement(success = true)
    }

    @Test
    fun definitiveFailureNeedsFreshDownloadedStatusBeforeRetry() {
        assertRestartSettlement(success = false)
    }

    @Test
    fun restartForOldBuildPublishesReplacementWithoutDispatch() {
        session.resume(host)
        val original = sample(host, info(2, status = InstallStatus.DOWNLOADED))!!
        val replacement = info(3, status = InstallStatus.DOWNLOADED)
        session.restart(host, original.id, { true }) {}
        sdk.reads.last()(replacement)
        assertEquals(0, sdk.completions.size)
        val latest = sample(host, replacement)!!
        assertEquals(3, latest.code)
        assertNotEquals(original.id, latest.id)
        session.restart(host, latest.id, { true }) {}
        sdk.reads.last()(replacement)
        assertEquals(1, sdk.completions.size)
    }

    @Test
    fun matchingPolledFailureReleasesInstallingOnlyAfterFreshDownload() {
        session.resume(host)
        val downloaded = info(2, status = InstallStatus.DOWNLOADED)
        val work = sample(host, downloaded)!!
        session.restart(host, work.id, { true }) {}
        sdk.reads.last()(downloaded)
        sdk.completions.single()(true)
        assertEquals(Phase.INSTALLING, sample(host, info(3, status = InstallStatus.FAILED))!!.phase)
        assertEquals(Phase.FAILED, sample(host, info(2, status = InstallStatus.FAILED))!!.phase)
        session.restart(host, work.id, { true }) {}
        sdk.reads.last()(info(2))
        assertEquals(1, sdk.completions.size)
        val ready = sample(host, downloaded)!!
        assertEquals(Phase.DOWNLOADED, ready.phase)
        assertEquals(true, ready.completionFailed)
        session.restart(host, work.id, { true }) {}
        sdk.reads.last()(downloaded)
        assertEquals(2, sdk.completions.size)
    }

    @Test
    fun installedBuildRetiresWorkEvenWhenPlayReadFails() {
        session.resume(host)
        val downloaded = info(2, status = InstallStatus.DOWNLOADED)
        val work = sample(host, downloaded)!!
        session.restart(host, work.id, { true }) {}
        sdk.reads.last()(downloaded)
        sdk.completions.single()(true)
        installedCode = 2
        var status: PlayUpdateSession.Reconciliation? = null
        session.reconcile(host, null, { true }) { status = it }
        sdk.reads.last()(null)
        assertEquals(false, status!!.fresh)
        assertEquals(Phase.INSTALLED, status!!.operation!!.phase)
        assertEquals(Phase.INSTALLED, sample(host, downloaded)!!.phase)
    }

    @Test
    fun channelDetachRetiresReplyAndReplacementRequiresFreshDownload() {
        val downloaded = info(2, status = InstallStatus.DOWNLOADED)
        session.resume(host)
        val work = sample(host, downloaded)!!
        val oldEngine = EngineMessenger()
        val oldCommands = PlayUpdateCommands(host, session, oldEngine) { _, _ -> {} }
        val original = oldEngine.call("restart", work.id)
        sdk.reads.last()(downloaded)
        assertEquals(1, sdk.completions.size)
        assertEquals(emptyList<Any?>(), original)

        oldCommands.detach()
        assertNull(oldEngine.handler)
        assertEquals(listOf("timedOut"), original)
        sdk.completions.single()(false)
        assertEquals(listOf("timedOut"), original)

        val replacement = Any()
        val newEngine = EngineMessenger()
        val newCommands = PlayUpdateCommands(replacement, session, newEngine) { _, _ -> {} }
        session.resume(replacement)
        val unknown = newEngine.call("reconcile")
        sdk.reads.last()(null)
        val cached = unknown.single() as Map<*, *>
        assertEquals("unavailable", cached["status"])
        assertEquals("failed", (cached["operation"] as Map<*, *>)["phase"])

        val refused = newEngine.call("restart", work.id)
        sdk.reads.last()(info(2))
        assertEquals(listOf("unavailable"), refused)
        assertEquals(1, sdk.completions.size)

        val recovered = newEngine.call("reconcile")
        sdk.reads.last()(downloaded)
        val fresh = recovered.single() as Map<*, *>
        assertEquals("ok", fresh["status"])
        assertEquals("downloaded", (fresh["operation"] as Map<*, *>)["phase"])
        val retry = newEngine.call("restart", work.id)
        sdk.reads.last()(downloaded)
        assertEquals(2, sdk.completions.size)
        sdk.completions.last()(true)
        assertEquals("installing", (retry.single() as Map<*, *>)["phase"])
        val duplicate = newEngine.call("restart", work.id)
        sdk.reads.last()(downloaded)
        assertEquals(listOf("unavailable"), duplicate)
        assertEquals(2, sdk.completions.size)
        newCommands.detach()
    }

    private class EngineMessenger : BinaryMessenger {
        var handler: BinaryMessenger.BinaryMessageHandler? = null

        override fun setMessageHandler(
            channel: String,
            handler: BinaryMessenger.BinaryMessageHandler?,
        ) {
            assertEquals("com.marko.unboundchat/play_update", channel)
            this.handler = handler
        }

        override fun send(channel: String, message: ByteBuffer?) =
            error("unexpected outbound message")

        override fun send(
            channel: String,
            message: ByteBuffer?,
            callback: BinaryMessenger.BinaryReply?,
        ) = error("unexpected outbound message")

        fun call(method: String, operation: String? = null): List<Any?> {
            val replies = mutableListOf<Any?>()
            val codec = StandardMethodCodec.INSTANCE
            val call = codec.encodeMethodCall(MethodCall(method, mapOf("operation" to operation)))
            call.flip()
            handler!!.onMessage(call) { envelope ->
                envelope!!.flip()
                replies += try {
                    codec.decodeEnvelope(envelope)
                } catch (error: FlutterException) {
                    error.code
                }
            }
            return replies
        }
    }

    private fun assertRestartSettlement(success: Boolean) {
        session.resume(host)
        val downloaded = info(2, status = InstallStatus.DOWNLOADED)
        val work = sample(host, downloaded)!!
        var settled: PlayUpdateSession.Work? = null
        session.restart(host, work.id, { true }) { settled = it }
        sdk.reads.last()(downloaded)
        assertEquals(1, sdk.completions.size)
        session.pause(host)
        val replacement = Any()
        session.resume(replacement)
        assertEquals(Phase.COMPLETING, sample(replacement, downloaded)!!.phase)
        sdk.completions.single()(success)
        assertEquals(if (success) Phase.INSTALLING else Phase.FAILED, settled!!.phase)
        val latest = sample(replacement, downloaded)!!
        assertEquals(if (success) Phase.INSTALLING else Phase.DOWNLOADED, latest.phase)
        assertEquals(1, latest.completionAttempt)
        assertEquals(!success, latest.completionFailed)
        session.restart(replacement, work.id, { true }) {}
        sdk.reads.last()(downloaded)
        assertEquals(if (success) 1 else 2, sdk.completions.size)
    }

    private fun select(owner: Any, info: AppUpdateInfo = info(2)): String {
        var value: String? = null
        session.check(owner, { true }) { value = it?.get("lease") as String? }
        sdk.reads.last()(info)
        return value!!
    }

    private fun sample(owner: Any, info: AppUpdateInfo): PlayUpdateSession.Work? {
        var value: PlayUpdateSession.Work? = null
        session.reconcile(owner, null, { true }) { value = it.operation }
        sdk.reads.last()(info)
        return value
    }

    // The pinned SDK constructs its value internally. No Android PendingIntent
    // is needed because the SDK boundary below records the arguments.
    private fun info(
        version: Int,
        status: Int = InstallStatus.UNKNOWN,
        availability: Int = UpdateAvailability.UPDATE_AVAILABLE,
    ): AppUpdateInfo = AppUpdateInfo.zzb(
        "test.app", version, availability, status, null, 0, 0, 0, 0, 0,
        null, null, null, null, emptyMap<Int, Set<Int>>(),
    )

    private class FakeSdk : PlayUpdateSession.Sdk<Any> {
        data class Start(val info: AppUpdateInfo, val options: AppUpdateOptions, val reply: (Phase) -> Unit)

        val reads = mutableListOf<(AppUpdateInfo?) -> Unit>()
        val starts = mutableListOf<Start>()
        val completions = mutableListOf<(Boolean) -> Unit>()

        override fun read(reply: (AppUpdateInfo?) -> Unit) { reads += reply }
        override fun allowed(info: AppUpdateInfo, options: AppUpdateOptions) = true
        override fun start(host: Any, info: AppUpdateInfo, options: AppUpdateOptions, reply: (Phase) -> Unit) {
            starts += Start(info, options, reply)
        }
        override fun complete(reply: (Boolean) -> Unit) { completions += reply }
    }
}
