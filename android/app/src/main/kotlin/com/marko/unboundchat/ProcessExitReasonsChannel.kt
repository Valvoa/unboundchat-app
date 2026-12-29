// SPDX-License-Identifier: MIT
package com.marko.unboundchat

import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * Answers why this app's previous processes died, from the OS's own record.
 *
 * Only numeric fields cross the channel. `description` and the trace stream
 * of ApplicationExitInfo can hold free text and are never read.
 */
class ProcessExitReasonsChannel(
    context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private val appContext = context.applicationContext
    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())

    fun start() {
        channel.setMethodCallHandler(this)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "currentProcessFingerprint") {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
                result.success(null)
                return
            }
            // Reading the boot counter may call system_server too.
            io.execute {
                val fingerprint = try {
                    processFingerprint(
                        pid = Process.myPid(),
                        startElapsedRealtimeMs = Process.getStartElapsedRealtime(),
                        bootCount = Settings.Global.getInt(
                            appContext.contentResolver, Settings.Global.BOOT_COUNT,
                        ),
                    )
                } catch (error: Exception) {
                    main.post { result.error("unavailable", null, null) }
                    return@execute
                }
                main.post { result.success(fingerprint) }
            }
            return
        }
        if (call.method != METHOD) {
            result.notImplemented()
            return
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            result.success(mapOf("supported" to false))
            return
        }
        val sinceMs = (call.argument<Number>("sinceMs"))?.toLong() ?: 0L
        // A binder call into system_server; keep it off the UI thread.
        io.execute {
            val reply: Map<String, Any> = try {
                mapOf("supported" to true, "records" to recentSince(sinceMs))
            } catch (_: Exception) {
                main.post { result.error("unavailable", null, null) }
                return@execute
            }
            main.post { result.success(reply) }
        }
    }

    private fun recentSince(sinceMs: Long): List<Map<String, Any>> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyList()
        val manager = appContext.getSystemService(ActivityManager::class.java)
            ?: return emptyList()
        val packageName = appContext.packageName
        return manager.getHistoricalProcessExitReasons(packageName, 0, MAX_RECORDS)
            // Only the main app process; service processes die on their own.
            .filter { it.processName == packageName && it.timestamp > sinceMs }
            .map {
                mapOf(
                    "reason" to it.reason,
                    "importance" to it.importance,
                    "status" to it.status,
                    "timestampMs" to it.timestamp,
                    "pssKb" to it.pss,
                    "pid" to it.pid,
                )
            }
    }

    private companion object {
        const val CHANNEL = "com.marko.unboundchat/process_exit_reasons"
        const val METHOD = "recentExitReasons"
        const val MAX_RECORDS = 5
        val io = Executors.newSingleThreadExecutor()
    }
}

/** No wall clock or engine-local time: both can change during a live process. */
internal fun processFingerprint(
    pid: Int,
    startElapsedRealtimeMs: Long,
    bootCount: Int,
): Map<String, Number> {
    require(pid > 0 && startElapsedRealtimeMs >= 0 && bootCount >= 0)
    return mapOf(
        "pid" to pid,
        "startElapsedRealtimeMs" to startElapsedRealtimeMs,
        "bootCount" to bootCount,
    )
}
