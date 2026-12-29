// SPDX-License-Identifier: MIT
package com.marko.unboundchat.update

import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.annotation.Keep
import androidx.core.content.pm.PackageInfoCompat
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import com.google.android.play.core.appupdate.AppUpdateInfo
import com.google.android.play.core.appupdate.AppUpdateManagerFactory
import com.google.android.play.core.appupdate.AppUpdateOptions
import com.google.android.play.core.install.model.AppUpdateType
import com.marko.unboundchat.MainActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** Only MainActivity looks this up. Device work and task settlement belong to the process. */
@Keep
class PlayUpdateChannel(host: MainActivity, messenger: BinaryMessenger) : Runnable {
    private val session = session(host.applicationContext)
    private val timer = Handler(Looper.getMainLooper())
    private val commands = PlayUpdateCommands(host, session, messenger) { within, expire ->
        val timeout = Runnable { expire() }
        timer.postDelayed(timeout, within)
        val cancel: () -> Unit = { timer.removeCallbacks(timeout) }
        cancel
    }
    private val observer = object : DefaultLifecycleObserver {
        override fun onResume(owner: LifecycleOwner) = session.resume(host)
        override fun onPause(owner: LifecycleOwner) = session.pause(host)
    }
    private val lifecycle = host.lifecycle

    init {
        lifecycle.addObserver(observer)
    }

    override fun run() {
        lifecycle.removeObserver(observer)
        commands.detach()
    }

    private companion object {
        var processSession: PlayUpdateSession<Activity>? = null

        fun session(app: Context): PlayUpdateSession<Activity> {
            processSession?.let { return it }
            val manager by lazy { AppUpdateManagerFactory.create(app) }
            var listening = false
            val sdk = object : PlayUpdateSession.Sdk<Activity> {
                override fun read(reply: (AppUpdateInfo?) -> Unit) {
                    try {
                        if (!listening) {
                            manager.registerListener { state -> processSession?.installStatus(state.installStatus()) }
                            listening = true
                        }
                        manager.appUpdateInfo.addOnCompleteListener { reply(if (it.isSuccessful) it.result else null) }
                    } catch (_: RuntimeException) {
                        reply(null)
                    }
                }

                override fun allowed(info: AppUpdateInfo, options: AppUpdateOptions) =
                    info.isUpdateTypeAllowed(options)

                override fun start(host: Activity, info: AppUpdateInfo, options: AppUpdateOptions, reply: (Phase) -> Unit) {
                    try {
                        manager.startUpdateFlow(info, host, options).addOnCompleteListener {
                            reply(when {
                                !it.isSuccessful -> Phase.FAILED
                                it.result == Activity.RESULT_CANCELED -> Phase.DECLINED
                                it.result != Activity.RESULT_OK -> Phase.FAILED
                                options.appUpdateType() == AppUpdateType.IMMEDIATE -> Phase.IMMEDIATE
                                else -> Phase.DOWNLOADING
                            })
                        }
                    } catch (_: RuntimeException) {
                        reply(Phase.FAILED)
                    }
                }

                override fun complete(reply: (Boolean) -> Unit) {
                    try {
                        manager.completeUpdate().addOnCompleteListener { reply(it.isSuccessful) }
                    } catch (_: RuntimeException) {
                        reply(false)
                    }
                }
            }
            return PlayUpdateSession(sdk, SystemClock::elapsedRealtime) {
                try {
                    @Suppress("DEPRECATION")
                    val installed = app.packageManager.getPackageInfo(app.packageName, 0)
                    PackageInfoCompat.getLongVersionCode(installed)
                } catch (_: PackageManager.NameNotFoundException) {
                    null
                } catch (_: RuntimeException) {
                    null
                }
            }.also { processSession = it }
        }
    }
}

/** Foreground channel registration and reply ownership, independent of the process session. */
internal class PlayUpdateCommands<Host : Any>(
    private val host: Host,
    private val session: PlayUpdateSession<Host>,
    messenger: BinaryMessenger,
    scheduleDeadline: (Long, () -> Unit) -> (() -> Unit),
) {
    private val channel = MethodChannel(messenger, "com.marko.unboundchat/play_update")
    private val replies = mutableSetOf<Reply>()

    init {
        channel.setMethodCallHandler { call, result ->
            val deadline = when (call.method) {
                "check", "reconcile" -> 6_000L
                "launch" -> 60_000L
                "restart" -> 15_000L
                "observe" -> 15 * 60_000L
                else -> { result.notImplemented(); return@setMethodCallHandler }
            }
            val reply = Reply(result) { replies.remove(it) }
            replies += reply
            reply.cancelDeadline = scheduleDeadline(deadline, reply::expire)
            val operation = call.argument<String>("operation")
            when (call.method) {
                "check" -> session.check(host, { reply.live }, reply::selection)
                "reconcile" -> session.reconcile(host, operation, { reply.live }, reply::status)
                "launch" -> session.launch(
                    host, call.argument<String>("lease").orEmpty(),
                    call.argument<Boolean>("immediate") == true, reply::requiredWork,
                )
                "restart" -> session.restart(host, operation.orEmpty(), { reply.live }, reply::requiredWork)
                "observe" -> reply.retire = session.observe(operation.orEmpty(), reply::work)
            }
        }
    }

    fun detach() {
        session.pause(host)
        channel.setMethodCallHandler(null)
        replies.toList().forEach { it.expire() }
    }

    private class Reply(
        result: MethodChannel.Result,
        finished: (Reply) -> Unit,
    ) {
        private var result: MethodChannel.Result? = result
        private var finished: ((Reply) -> Unit)? = finished
        val live get() = result != null
        var retire: () -> Unit = {}
        var cancelDeadline: () -> Unit = {}

        fun expire() = finish { it.error("timedOut", null, null) }

        fun selection(value: Map<String, Any?>?) =
            finish { if (value == null) it.error("unavailable", null, null) else it.success(value) }

        fun status(value: PlayUpdateSession.Reconciliation) = finish { it.success(value.wire()) }

        fun work(value: PlayUpdateSession.Work?) = finish { it.success(value?.wire()) }

        fun requiredWork(value: PlayUpdateSession.Work?) =
            finish { if (value == null) it.error("unavailable", null, null) else it.success(value.wire()) }

        private fun finish(send: (MethodChannel.Result) -> Unit) {
            val pending = result ?: return
            result = null
            cancelDeadline()
            cancelDeadline = {}
            retire()
            retire = {}
            finished?.invoke(this)
            finished = null
            send(pending)
        }
    }
}
