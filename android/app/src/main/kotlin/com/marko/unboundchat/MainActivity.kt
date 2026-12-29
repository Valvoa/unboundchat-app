// SPDX-License-Identifier: MIT
package com.marko.unboundchat

import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.WindowManager
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher
import androidx.core.view.WindowCompat
import com.marko.unboundchat.hermes.HermesAndroidFcmNative
import com.marko.unboundchat.hermes.HermesAppVisibility
import io.flutter.embedding.android.FlutterFragment
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.android.RenderMode
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterFragmentActivity() {
    private var backInvokedCallback: OnBackInvokedCallback? = null
    private var loggedDeadSystemBackFailure = false
    private var engineHolder: StreamingEngineHolder? = null
    private var detachPlayUpdates: Runnable? = null
    private val hostRecovery = StreamingHostRecovery()

    // Native preferences are available before the engine/fragment attaches.
    // Keep this host stable if the next-start preference changes while open.
    private val selectedRenderMode by lazy { RenderModePreferences.read(this) }
    override fun getRenderMode(): RenderMode = selectedRenderMode

    internal fun activeRenderMode(): RenderMode =
        supportFragmentManager.fragments.filterIsInstance<FlutterFragment>()
            .firstOrNull()?.renderMode ?: selectedRenderMode

    override fun onCreate(savedInstanceState: Bundle?) {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        // FlutterFragmentActivity creates or restores its FlutterFragment
        // inside super.onCreate, and the fragment looks the cached engine up
        // by id right there, so the process engine must be cached first.
        // A restored fragment attaches (configureFlutterEngine) in there too.
        StreamingEngineHolder.beforeHostCreate(application, ::newEngineLaunch) { holder ->
            engineHolder = holder
            super.onCreate(savedInstanceState)
        }
        HermesAndroidFcmNative.captureTap(this, intent)

        // A task preview captured while leaving the app can contain a chat,
        // because the Flutter app lock is applied when the user returns.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            setRecentsScreenshotEnabled(false)
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val callback = OnBackInvokedCallback { dispatchBackPressedSafely() }
            onBackInvokedDispatcher.registerOnBackInvokedCallback(
                OnBackInvokedDispatcher.PRIORITY_DEFAULT,
                callback
            )
            backInvokedCallback = callback
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        HermesAndroidFcmNative.captureTap(this, intent)
    }

    override fun onStart() {
        super.onStart()
        HermesAppVisibility.onActivityStarted()
    }

    override fun onPause() {
        // Older Android versions have no recents-only screenshot switch.
        // Secure the window while it is leaving the foreground instead.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
        engineHolder?.desktopCapture?.enforce()
        // Flutter permanently ignores lifecycle events on an evicted fragment.
        // Recreate only on foreground return, after pending picker results have
        // reached this host. beforeHostCreate republishes the same live engine
        // before the replacement fragment restores, without running Dart again.
        hostRecovery.onResume(!isFinishing && !isDestroyed && !isChangingConfigurations) {
            Log.i(TAG, "engine_host_recovery_started")
            recreate()
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) engineHolder?.desktopCapture?.enforce()
    }

    override fun onStop() {
        HermesAppVisibility.onActivityStopped()
        super.onStop()
    }

    // Only the cached-engine fragment honours shouldDestroyEngineWithHost():
    // a provided engine is built withNewEngine(), whose arguments hard-code
    // destroy-with-fragment, so 1.5.156's engine still died with every host.
    override fun getCachedEngineId(): String = StreamingEngineHolder.ENGINE_ID

    // The process holder retires idle engines AFTER the embedding detaches.
    override fun shouldDestroyEngineWithHost(): Boolean = false

    /** Exactly what doInitialFlutterViewRun would use for a new engine. */
    private fun newEngineLaunch(): StreamingEngineHolder.Launch {
        screenAwakeEnabled = false
        val bundle: String? = appBundlePath
        return StreamingEngineHolder.Launch(
            initialRoute = initialRoute
                ?: intent.data?.takeIf { shouldHandleDeeplinking() }?.toString()
                ?: "/",
            appBundlePath = bundle,
            entrypoint = dartEntrypointFunctionName,
            libraryUri = dartEntrypointLibraryUri,
            args = dartEntrypointArgs,
        )
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        // The handler holds only the application context. Reattaching replaces
        // the same engine channel without retaining a retired Activity.
        DatabaseKeyDurabilityChannel(applicationContext, flutterEngine.dartExecutor.binaryMessenger).start()
        // FlutterEngine(app) already registered generated plugins. The other
        // custom channels belong to the holder; this host only borrows them.
        io.flutter.plugin.common.MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.marko.unboundchat/device_scanner"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "permanentlyDenied" -> result.success(
                    androidx.core.content.ContextCompat.checkSelfPermission(
                        this, android.Manifest.permission.CAMERA
                    ) != android.content.pm.PackageManager.PERMISSION_GRANTED &&
                        !androidx.core.app.ActivityCompat.shouldShowRequestPermissionRationale(
                            this, android.Manifest.permission.CAMERA
                        )
                )
                "openSettings" -> {
                    startActivity(Intent(
                        android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        android.net.Uri.parse("package:$packageName")
                    ))
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        // The engine can survive Activity recreation while the add page remains
        // open. Reapply its process-owned request to the replacement window.
        if (screenAwakeEnabled) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        io.flutter.plugin.common.MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.marko.unboundchat/screen_awake"
        ).setMethodCallHandler { call, result ->
            if (call.method != "setEnabled") {
                result.notImplemented()
            } else if (call.arguments !is Boolean) {
                result.error("invalid_shape", null, null)
            } else {
                screenAwakeEnabled = call.arguments as Boolean
                if (screenAwakeEnabled) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                result.success(null)
            }
        }
        // The Play distribution alone provides this foreground channel.
        detachPlayUpdates = attachPlayUpdates(flutterEngine)
        engineHolder?.attach(this)
        hostRecovery.onAttached()
    }

    private fun attachPlayUpdates(engine: FlutterEngine): Runnable? {
        val adapter = try {
            Class.forName("com.marko.unboundchat.update.PlayUpdateChannel")
        } catch (_: ClassNotFoundException) {
            // The class is absent in the FOSS source set.
            return null
        }
        return adapter.getConstructor(
            MainActivity::class.java, io.flutter.plugin.common.BinaryMessenger::class.java
        ).newInstance(this, engine.dartExecutor.binaryMessenger) as Runnable
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        // Keep engineHolder: a picker this host started can still answer here
        // after the engine moved on to another host.
        io.flutter.plugin.common.MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.marko.unboundchat/device_scanner"
        ).setMethodCallHandler(null)
        io.flutter.plugin.common.MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.marko.unboundchat/screen_awake"
        ).setMethodCallHandler(null)
        detachPlayUpdates?.run()
        detachPlayUpdates = null
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        engineHolder?.detach(this)
        hostRecovery.onDetached()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (engineHolder?.downloads?.onActivityResult(requestCode, resultCode, data) == true) return
        if (engineHolder?.media?.onActivityResult(requestCode, resultCode, data) == true) return
        super.onActivityResult(requestCode, resultCode, data)
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        dispatchBackPressedSafely()
    }

    override fun onDestroy() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            backInvokedCallback?.let {
                onBackInvokedDispatcher.unregisterOnBackInvokedCallback(it)
            }
            backInvokedCallback = null
        }

        super.onDestroy()
    }

    private fun dispatchBackPressedSafely() {
        try {
            onBackPressedDispatcher.onBackPressed()
        } catch (error: RuntimeException) {
            if (!error.isAndroidSystemDeath()) {
                throw error
            }

            if (!loggedDeadSystemBackFailure) {
                Log.w(TAG, "Ignoring Android system death during Back dispatch", error)
                loggedDeadSystemBackFailure = true
            }
        }
    }

    private fun Throwable.isAndroidSystemDeath(): Boolean {
        var current: Throwable? = this
        while (current != null) {
            val name = current.javaClass.name
            if (
                name == DEAD_SYSTEM_EXCEPTION ||
                name == DEAD_SYSTEM_RUNTIME_EXCEPTION
            ) {
                return true
            }
            current = current.cause
        }
        return false
    }

    private companion object {
        private var screenAwakeEnabled = false
        const val TAG = "MainActivity"
        const val DEAD_SYSTEM_EXCEPTION = "android.os.DeadSystemException"
        const val DEAD_SYSTEM_RUNTIME_EXCEPTION = "android.os.DeadSystemRuntimeException"
    }
}
