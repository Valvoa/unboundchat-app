// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.Context
import android.content.Intent
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** FOSS never enters the Play installation-id namespace. */
internal object HermesPushRegistration {
    private var sink: io.flutter.plugin.common.EventChannel.EventSink? = null
    private var events: io.flutter.plugin.common.EventChannel? = null
    fun attach(messenger: io.flutter.plugin.common.BinaryMessenger) {
        detach()
        events = io.flutter.plugin.common.EventChannel(messenger, "com.marko.unboundchat/hermes_unifiedpush/events").also {
            it.setStreamHandler(object : io.flutter.plugin.common.EventChannel.StreamHandler {
                override fun onListen(args: Any?, events: io.flutter.plugin.common.EventChannel.EventSink) { sink = events }
                override fun onCancel(args: Any?) { sink = null }
            })
        }
    }
    fun detach() {
        sink = null
        events?.setStreamHandler(null)
        events = null
    }
    fun emit(event: Map<String, Any>) { if (event["type"] == "unifiedpush") sink?.success(event) }

    fun currentInstallationId(context: Context, result: MethodChannel.Result) {
        result.error("push_unsupported", null, null)
    }
    fun handle(context: Context, call: MethodCall, result: MethodChannel.Result): Boolean {
        if (call.method !in setOf("pushInstance", "departPush", "currentPushRegistration", "choosePushDistributor", "showPushUnavailable", "pendingPushDeparture", "finishPushDeparture")) return false
        try {
            val store = HermesUnifiedPushStore(context)
            when (call.method) {
                "pendingPushDeparture" -> result.success(store.pendingDeparture())
                "finishPushDeparture" -> {
                    val instance = call.arguments as? String ?: error("push_instance_invalid")
                    store.finishDeparture(instance)
                    HermesUnifiedPushService.record(context, "push_unregister_ok")
                    result.success(null)
                }
                "pushInstance" -> {
                    HermesUnifiedPushService.record(context, "push_register_started")
                    result.success(store.instance())
                }
                "departPush" -> {
                    HermesDistributorPicker.cancel()
                    result.success(store.depart())
                    HermesUnifiedPushService.record(context, "push_unregister_started")
                }
                "currentPushRegistration" -> result.success(store.credential())
                "showPushUnavailable" -> {
                    val message = call.arguments as? String
                    if (message == null || message.length > 512 || !HermesAppVisibility.isForeground()) result.success(false)
                    else {
                        context.startActivity(Intent(context, HermesDistributorPicker::class.java)
                            .putExtra("message", message).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        result.success(true)
                    }
                }
                "choosePushDistributor" -> {
                    val choices = (call.arguments as? List<*>)?.filterIsInstance<String>().orEmpty()
                    if (choices.size !in 2..32 || !HermesAppVisibility.isForeground()) result.success(null)
                    else HermesDistributorPicker.open(context, choices, result)
                }
            }
        } catch (error: Exception) {
            HermesUnifiedPushService.failed(context, "push_failed", error)
            result.error("hermes_push_unavailable", null, null)
        }
        return true
    }
}
