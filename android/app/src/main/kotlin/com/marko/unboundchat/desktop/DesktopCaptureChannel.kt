// SPDX-License-Identifier: MIT
package com.marko.unboundchat.desktop

import android.app.Activity
import android.util.Log
import android.view.WindowManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** The engine owns this channel. Only its attached viewer window is protected.
 * Owners overlap while Flutter removes an old platform view after route close.
 */
class DesktopCaptureChannel(messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "com.marko.unboundchat/desktop_capture")
    private val owners = mutableSetOf<String>()
    private var activity: Activity? = null
    private val ownership = DesktopCaptureOwnership()

    fun start() = channel.setMethodCallHandler(this)

    fun attach(host: Activity) {
        if (activity !== host) ownership.newHost()
        activity = host
        enforce()
    }

    fun detach(host: Activity) {
        if (activity === host) activity = null
        // Do not clear a retiring window while it may still contain pixels.
    }

    /** The host calls this after its ordinary foreground screenshot policy. */
    fun enforce() {
        try {
            val host = activity ?: return
            val secure = (host.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE) != 0
            when (ownership.apply(owners.isNotEmpty(), secure, host.hasWindowFocus())) {
                DesktopCaptureOwnership.Action.PROTECT -> {
                    host.window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    Log.i("DesktopCapture", "{\"code\":\"desktop_capture_enforce_ok\",\"owners\":${owners.size}}")
                }
                DesktopCaptureOwnership.Action.RELEASE -> {
                    host.window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    Log.i("DesktopCapture", "{\"code\":\"desktop_capture_focus_release_ok\",\"owners\":0}")
                }
                DesktopCaptureOwnership.Action.NONE -> Unit
            }
        } catch (error: RuntimeException) {
            Log.e("DesktopCapture", "{\"code\":\"desktop_capture_enforce_failed\",\"errorType\":\"RuntimeException\"}")
            throw error
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val owner = arguments?.get("owner") as? String
        if (arguments?.size != 1 || owner == null || !Regex("[0-9a-f]{32}").matches(owner)) {
            Log.w("DesktopCapture", "{\"code\":\"desktop_capture_blocked\",\"reason\":\"invalid_owner\"}")
            result.error("desktop_capture_blocked", null, null)
            return
        }
        try {
            when (call.method) {
                "protect" -> {
                    val host = activity
                    if (host == null || host.isFinishing || host.isDestroyed) {
                        Log.w("DesktopCapture", "{\"code\":\"desktop_capture_blocked\",\"reason\":\"host_unavailable\"}")
                        result.success(false)
                        return
                    }
                    owners.add(owner)
                    enforce()
                    val secure = (host.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE) != 0
                    Log.i("DesktopCapture", "{\"code\":\"desktop_capture_protect_ok\",\"owners\":${owners.size},\"secure\":$secure}")
                    result.success(secure)
                }
                "release" -> {
                    val removed = owners.remove(owner)
                    // The caller waits until its platform view has been removed.
                    // Background screenshot policy remains owned by MainActivity.
                    if (removed) enforce()
                    Log.i("DesktopCapture", "{\"code\":\"desktop_capture_release_ok\",\"owners\":${owners.size}}")
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        } catch (error: RuntimeException) {
            Log.e("DesktopCapture", "{\"code\":\"desktop_capture_failed\",\"errorType\":\"RuntimeException\"}")
            result.error("desktop_capture_blocked", null, null)
        }
    }

    fun dispose() {
        // Destruction removes the engine's surfaces. Never uncover an old host.
        activity = null
        owners.clear()
        channel.setMethodCallHandler(null)
    }
}
