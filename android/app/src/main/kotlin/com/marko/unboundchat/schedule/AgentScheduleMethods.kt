// SPDX-License-Identifier: MIT
package com.marko.unboundchat.schedule

import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** The same protocol routes both engines to the authoritative OS registration. */
internal class AgentScheduleMethods(
    private val register: (Long?) -> Unit,
    private val unregister: () -> Unit,
    private val timeZone: () -> String,
    private val wakeState: () -> Map<String, Any> = { emptyMap() },
    private val dispatch: (() -> Unit) -> Unit = { it() },
) {
    fun handle(call: MethodCall, reply: MethodChannel.Result) {
        dispatch {
            try {
                when (call.method) {
                    "register" -> {
                        val due = call.argument<Number>("dueAtMs")?.toLong()
                        require(due == null || due >= 0)
                        register(due)
                        reply.success(wakeState())
                    }
                    "unregister" -> { unregister(); reply.success(wakeState()) }
                    "timeZone" -> reply.success(timeZone())
                    else -> reply.notImplemented()
                }
            } catch (error: Exception) {
                // Never send SDK messages or WorkManager input data to Dart.
                // The awaiting platform adapter emits the exported log event.
                reply.error("agent_cron_failure_unclassified", null, null)
            }
        }
    }
}
