// SPDX-License-Identifier: MIT
package com.marko.unboundchat

import android.app.Application
import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.dexterous.flutterlocalnotifications.ActionBroadcastReceiver
import com.mr.flutter.plugin.filepicker.FilePickerPlugin
import com.marko.unboundchat.browser.BrowserActionRegistration
import com.marko.unboundchat.downloads.DownloadTreeChannel
import com.marko.unboundchat.desktop.DesktopCaptureChannel
import com.marko.unboundchat.google.GoogleConnectorAuthorizationChannel
import com.marko.unboundchat.hermes.HermesBackgroundSendChannel
import com.marko.unboundchat.hermes.HermesAndroidFcmNative
import com.marko.unboundchat.hermes.HermesMediaExportChannel
import com.marko.unboundchat.schedule.AgentScheduleChannel
import com.pravera.flutter_foreground_task.service.ForegroundServiceManager
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * The process owns the UI engine; each MainActivity borrows it through
 * FlutterEngineCache. Owns registrations once, and never stores an Activity
 * after host detach. Idle retirement is the only path that destroys it.
 */
internal class StreamingEngineHolder private constructor(
    private val app: Application,
    launch: Launch,
) {
    /** What FlutterActivityAndFragmentDelegate.doInitialFlutterViewRun would run. */
    data class Launch(
        val initialRoute: String,
        val appBundlePath: String?,
        val entrypoint: String,
        val libraryUri: String?,
        val args: List<String>?,
    )

    companion object {
        /** Saved in every FlutterFragment's arguments; never change it. */
        const val ENGINE_ID = "com.marko.unboundchat/ui_engine"
        private const val RETRY_MIN_MS = 100L
        private const val RETRY_MAX_MS = 5000L

        private val slot = StreamingEngineSlot<StreamingEngineHolder, FlutterEngine>(
            ENGINE_ID,
            object : StreamingEngineSlot.Cache<FlutterEngine> {
                override fun get(id: String) = FlutterEngineCache.getInstance().get(id)
                override fun put(id: String, engine: FlutterEngine) =
                    FlutterEngineCache.getInstance().put(id, engine)
                override fun remove(id: String) = FlutterEngineCache.getInstance().remove(id)
            },
        ) { it.engine }

        fun beforeBackgroundSend(app: Application, ready: (StreamingEngineHolder) -> Unit) {
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(app)
            loader.ensureInitializationComplete(app, null)
            slot.beforeHostCreate({
                StreamingEngineHolder(app, Launch("/", null, "hermesBackgroundSendMain", null, null))
            }, ready)
        }

        /** Runs [hostCreate] (the Activity's super.onCreate) once the engine is cached. */
        fun beforeHostCreate(
            app: Application,
            launch: () -> Launch,
            hostCreate: (StreamingEngineHolder) -> Unit,
        ): StreamingEngineHolder = slot.beforeHostCreate({ StreamingEngineHolder(app, launch()) }, hostCreate)
    }
    /** A WorkManager wake and the Activity always borrow the same owner. */
    fun drainBackgroundSend(complete: (Boolean) -> Unit) {
        backgroundSends++
        updateNativeWork()
        val started = android.os.SystemClock.elapsedRealtime()
        fun finish(success: Boolean) {
            backgroundSends--
            updateNativeWork()
            complete(success)
            retireWhenIdle()
        }
        fun dispatch() {
            MethodChannel(messenger, HermesBackgroundSendChannel.CHANNEL).invokeMethod(
                "drain", null, object : MethodChannel.Result {
                    override fun success(result: Any?) = finish(result == true)
                    override fun error(code: String, message: String?, details: Any?) = finish(false)
                    override fun notImplemented() {
                        // Startup installs the handler only after local ownership
                        // is ready. Hold the engine while that startup settles.
                        if (android.os.SystemClock.elapsedRealtime() - started >= 120000) finish(false)
                        else main.postDelayed({ dispatch() }, 500)
                    }
                },
            )
        }
        dispatch()
    }

    private var backgroundSends = 0
    private fun updateNativeWork() = binding.setNativeWork(mediaBusy || downloadsBusy || backgroundSends > 0)

    val engine = FlutterEngine(app)
    private var preparingRetirement = false
    private var retryDelay = RETRY_MIN_MS
    private val main = Handler(Looper.getMainLooper())
    private val retry = Runnable { retireWhenIdle() }
    private val messenger = engine.dartExecutor.binaryMessenger
    private val ownerChannel = MethodChannel(messenger, "com.marko.unboundchat/streaming_engine")
    // A picker's result can arrive in a later Activity; until every export is
    // replied, the engine (and the Dart vault hold behind it) must not retire.
    private var mediaBusy = false
    private var downloadsBusy = false
    val downloads = DownloadTreeChannel(app, messenger) { busy ->
        downloadsBusy = busy
        updateNativeWork()
        if (!busy) retireWhenIdle()
    }.also { it.start() }
    val media: HermesMediaExportChannel = HermesMediaExportChannel(app, messenger) { busy ->
        mediaBusy = busy
        updateNativeWork()
        if (!busy) retireWhenIdle()
    }.also { it.start() }
    private val fcm = HermesAndroidFcmNative.channel(app, messenger).also { it.start() }
    private val renderMode = RenderModeChannel(app, messenger).also { it.start() }
    private val exits = ProcessExitReasonsChannel(app, messenger).also { it.start() }
    private val schedules = AgentScheduleChannel(app, engine)
    private val outbound = HermesBackgroundSendChannel(app, messenger)
    private val keyDurability = DatabaseKeyDurabilityChannel(app, messenger).also { it.start() }
    private val google = GoogleConnectorAuthorizationChannel(app, messenger).also { it.start() }
    val desktopCapture = DesktopCaptureChannel(messenger).also { it.start() }

    private val binding: StreamingEngineBinding<MainActivity> = StreamingEngineBinding(
        attachChannels = { activity ->
            if (!engine.plugins.has(FilePickerPlugin::class.java)) {
                engine.plugins.add(FilePickerPlugin())
            }
            renderMode.onAttached(activity.activeRenderMode())
            media.attach(activity)
            downloads.attach(activity)
            desktopCapture.attach(activity)
        },
        detachChannels = { activity ->
            media.detach(activity)
            downloads.detach(activity)
            desktopCapture.detach(activity)
            // Its teardown keeps both a private Activity field and an event
            // handler capturing the old delegate. Retire both, then let the
            // next host use normal ActivityAware attach on a fresh instance.
            engine.plugins.remove(FilePickerPlugin::class.java)
            EventChannel(messenger, "miguelruivo.flutter.plugins.filepickerevent")
                .setStreamHandler(null)
        },
    )

    init {
        BrowserActionRegistration.register(engine)
        ownerChannel.setMethodCallHandler { call, result ->
            if (call.method == "invalidateNotificationActions") {
                val id = call.argument<Int>("id")
                if (id == null || id !in 0x48000000..0x4fffffff) {
                    result.success(false)
                } else {
                    try {
                        // Plugin 21 uses UPDATE_CURRENT with ID*16+index and
                        // ignores actionId in PendingIntent identity. Retire
                        // old tokens so an old tap cannot approve a new wait.
                        val intent = Intent(app, ActionBroadcastReceiver::class.java)
                            .setAction(ActionBroadcastReceiver.ACTION_TAPPED)
                        val flags = PendingIntent.FLAG_NO_CREATE or
                            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M)
                                PendingIntent.FLAG_IMMUTABLE else 0)
                        for (index in 0..1) {
                            PendingIntent.getBroadcast(app, id * 16 + index, intent, flags)
                                ?.cancel()
                        }
                        result.success(true)
                    } catch (error: RuntimeException) {
                        // Dart logs this refusal and keeps both buttons hidden.
                        result.success(false)
                    }
                }
            } else if (call.method != "setOwner") {
                result.notImplemented()
            } else if (call.arguments !is Boolean) {
                result.error("invalid_owner", null, null)
            } else {
                binding.setOwner(call.arguments as Boolean)
                result.success(null)
                retireWhenIdle()
            }
        }
        engine.addEngineLifecycleListener(object : FlutterEngine.EngineLifecycleListener {
            override fun onPreEngineRestart() {
                // A debug restart also loses the old Dart lease ledger.
                binding.setOwner(false)
                val foreground = ForegroundServiceManager()
                if (foreground.isRunningService()) foreground.stop(app)
                retireWhenIdle()
            }
            override fun onEngineWillDestroy() {
                // Raw Context.stopService can trigger the plugin's auto-restart.
                // Use its API_STOP protocol, including clearing saved options.
                val foreground = ForegroundServiceManager()
                try {
                    if (foreground.isRunningService()) foreground.stop(app)
                } catch (error: RuntimeException) {
                    Log.e("StreamingEngine", "foreground_stop_failed")
                    throw error
                }
                media.dispose()
                downloads.dispose()
                fcm.dispose()
                exits.dispose()
                renderMode.dispose()
                schedules.dispose()
                outbound.dispose()
                google.dispose()
                desktopCapture.dispose()
                ownerChannel.setMethodCallHandler(null)
                main.removeCallbacks(retry)
                slot.withdraw(this@StreamingEngineHolder)
            }
        })
        // The embedding never starts a cached engine (doInitialFlutterViewRun
        // returns early for a cached id), so start it the way it would have.
        engine.navigationChannel.setInitialRoute(launch.initialRoute)
        val bundle = launch.appBundlePath?.takeIf { it.isNotEmpty() }
            ?: FlutterInjector.instance().flutterLoader().findAppBundlePath()
        val entrypoint = if (launch.libraryUri == null) {
            DartExecutor.DartEntrypoint(bundle, launch.entrypoint)
        } else {
            DartExecutor.DartEntrypoint(bundle, launch.libraryUri, launch.entrypoint)
        }
        engine.dartExecutor.executeDartEntrypoint(entrypoint, launch.args)
    }

    fun attach(activity: MainActivity) {
        retryDelay = RETRY_MIN_MS
        binding.attach(activity)
    }

    fun detach(activity: MainActivity) {
        if (binding.detach(activity)) retireWhenIdle()
    }

    private fun retireWhenIdle() {
        // Let plugin detach and the owner reply finish before asking Dart to
        // settle its idle file handles. Activity detach is not isolate death.
        main.post {
            if (!binding.shouldRetire() || preparingRetirement) return@post
            val foreground = ForegroundServiceManager()
            if (foreground.isRunningService()) {
                try {
                    foreground.stop(app)
                    main.removeCallbacks(retry)
                    main.postDelayed(retry, RETRY_MIN_MS)
                } catch (error: RuntimeException) {
                    Log.e("StreamingEngine", "foreground_stop_failed")
                    // Keep the engine until a later admission can settle debt.
                }
                return@post
            }
            preparingRetirement = true
            val revision = binding.revision
            val timeout = Runnable {
                preparingRetirement = false
                Log.w("StreamingEngine", "engine_prepare_destroy_timed_out")
                // A missing reply is unknown; never kill unjoined Dart owners.
            }
            main.postDelayed(timeout, 5000)
            ownerChannel.invokeMethod("prepareDestroy", null, object : MethodChannel.Result {
                override fun success(result: Any?) {
                    main.removeCallbacks(timeout)
                    preparingRetirement = false
                    if (result == true) {
                        retryDelay = RETRY_MIN_MS
                        retirePrepared(revision)
                    } else if (binding.shouldRetire()) {
                        // Startup, a queued lease admission or Dart's own file
                        // fence can still be settling. Recheck ownership later,
                        // backing off so a long "not yet" is not a busy poll.
                        main.removeCallbacks(retry)
                        main.postDelayed(retry, retryDelay)
                        retryDelay = minOf(retryDelay * 2, RETRY_MAX_MS)
                    }
                }
                override fun error(code: String, message: String?, details: Any?) {
                    main.removeCallbacks(timeout)
                    preparingRetirement = false
                    Log.e("StreamingEngine", "engine_prepare_destroy_failed")
                }
                override fun notImplemented() {
                    main.removeCallbacks(timeout)
                    preparingRetirement = false
                    // Startup can exit before the Dart service is constructed.
                    // No handler plus no native owner means no lease admission
                    // occurred. Preserve the embedding's ordinary idle exit.
                    Log.i("StreamingEngine", "engine_prepare_destroy_unavailable")
                    retirePrepared(revision)
                }
            })
        }
    }

    private fun retirePrepared(revision: Long) {
        if (binding.canRetire(revision)) {
            binding.dispose()
            // The next MainActivity must create and cache a fresh engine.
            slot.withdraw(this)
            Log.i("StreamingEngine", "engine_retired")
            engine.destroy()
        } else if (binding.shouldRetire()) {
            // An intervening host may have opened fresh owners.
            retireWhenIdle()
        }
    }
}
