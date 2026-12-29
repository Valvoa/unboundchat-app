// SPDX-License-Identifier: MIT
package com.marko.unboundchat

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.RenderMode
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** Engine-owned channel: no Activity references survive host detach. */
internal class RenderModeChannel(context: Context, messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler {
    private val preferences = context.applicationContext.getSharedPreferences(
        RenderModePreferences.FILE, Context.MODE_PRIVATE,
    )
    private val channel = MethodChannel(messenger, "com.marko.unboundchat/render_mode")
    private val main = Handler(Looper.getMainLooper())
    private var activeMode: RenderMode? = null
    private val pendingActiveReads = mutableListOf<MethodChannel.Result>()

    fun start() = channel.setMethodCallHandler(this)

    fun onAttached(mode: RenderMode) {
        activeMode = mode
        pendingActiveReads.toList().also { pendingActiveReads.clear() }
            .forEach { it.success(mode.name) }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        pendingActiveReads.forEach { it.error("host_unavailable", null, null) }
        pendingActiveReads.clear()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getMode" -> result.success(resolveRenderMode(preferences.all[RenderModePreferences.KEY] as? String).name)
            "getActiveMode" -> {
                val mode = activeMode
                if (mode == null) pendingActiveReads.add(result) else result.success(mode.name)
            }
            "setMode" -> {
                val mode = call.arguments as? String
                if (mode != "texture" && mode != "surface") {
                    result.error("invalid_render_mode", null, null)
                    return
                }
                // Acknowledge durable storage, off the UI thread, before Dart
                // shows the choice as saved. Never change a live FlutterView.
                io.execute {
                    try {
                        val saved = preferences.edit().putString(RenderModePreferences.KEY, mode).commit()
                        main.post {
                            if (saved) result.success(null)
                            else result.error("render_mode_write_failed", null, null)
                        }
                    } catch (error: RuntimeException) {
                        main.post { result.error("render_mode_write_failed", null, null) }
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    private companion object {
        val io = Executors.newSingleThreadExecutor()
    }
}
