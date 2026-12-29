// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject

object HermesAndroidFcmNative {
    private const val METHOD_CHANNEL = "com.marko.unboundchat/hermes_fcm/methods"
    private const val EVENT_CHANNEL = "com.marko.unboundchat/hermes_fcm/events"
    private const val PREFERENCES = "hermes_fcm_signals"
    private val mainHandler = Handler(Looper.getMainLooper())
    private var queue: HermesSignalQueue? = null
    private var eventListener: ((Map<String, Any>) -> Unit)? = null

    @Synchronized
    fun queue(context: Context): HermesSignalQueue {
        val current = queue
        if (current != null) return current
        return HermesSignalQueue(
            SharedPreferencesSignalStorage(
                context.applicationContext.getSharedPreferences(
                    PREFERENCES,
                    Context.MODE_PRIVATE,
                ),
            ),
        ).also { queue = it }
    }

    @Synchronized
    fun setEventListener(listener: ((Map<String, Any>) -> Unit)?) {
        eventListener = listener
    }

    fun emit(event: Map<String, Any>) {
        mainHandler.post { deliver(event) }
    }

    @Synchronized
    private fun deliver(event: Map<String, Any>) {
        eventListener?.invoke(event)
        HermesPushRegistration.emit(event)
    }

    fun captureTap(context: Context, intent: Intent?) {
        if (intent == null) return
        val extras = buildMap<String, String?> {
            for (key in intent.extras?.keySet().orEmpty()) {
                put(key, intent.extras?.get(key)?.toString())
            }
        }
        val signal = HermesE2eWake.extractTap(intent.component?.className, intent.action, extras)
            ?: HermesNotificationIntent.extract(
            intent.component?.className,
            intent.action,
            extras,
        ) ?: return
        HermesNotificationTapCapture.capture(signal, queue(context),
            { HermesWakeDiagnostics.record(context, it) }, ::emit) {
            intent.action = null
            intent.removeExtra(HermesNotificationIntent.MARKER_KEY)
        }
    }

    fun channel(
        context: Context,
        messenger: BinaryMessenger,
    ): HermesAndroidFcmChannel {
        HermesPushRegistration.attach(messenger)
        return HermesAndroidFcmChannel(
            context.applicationContext,
            MethodChannel(messenger, METHOD_CHANNEL),
            EventChannel(messenger, EVENT_CHANNEL),
        )
    }
}

class HermesAndroidFcmChannel(
    private val context: Context,
    private val methodChannel: MethodChannel,
    private val eventChannel: EventChannel,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private var eventSink: EventChannel.EventSink? = null

    fun start() {
        HermesDirectBoot.afterUnlock(context)
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    fun dispose() {
        HermesPushRegistration.detach()
        HermesAndroidFcmNative.setEventListener(null)
        eventSink = null
        eventChannel.setStreamHandler(null)
        methodChannel.setMethodCallHandler(null)
    }

    override fun onMethodCall(
        call: io.flutter.plugin.common.MethodCall,
        result: MethodChannel.Result,
    ) {
        if (HermesPushRegistration.handle(context, call, result)) return
        when (call.method) {
            "drainServerAlertOutcomes" -> result.success(ServerAlertOutcomes.drain(context))
            "setNotificationStrings" -> {
                val strings = HermesNotificationStrings.validate(call.arguments)
                if (strings == null) {
                    result.error("invalid_notification_strings", null, null)
                } else if (!HermesNotificationStrings.store(
                        HermesNotificationStrings.preferences(context), strings,
                    )) {
                    result.error("notification_strings_save_failed", null, null)
                } else {
                    HermesNotificationChannels.update(context, create = false)
                    result.success(null)
                }
            }
            "showPreview" -> {
                val local = HermesPreviewPolicy.localPreview(call.arguments)
                if (local == null) result.error("invalid_preview", null, null)
                else {
                    val (signal, preview) = local
                    val state = HermesPreviewScheduler.store(context)
                    state.resolveLocalSignal(signal)?.let { (resolved, generation) ->
                        HermesPreviewDelivery.publish(resolved, preview,
                            { state.allowsLocal(resolved, generation) }, HermesPreviewNotifier(context))
                    }
                    result.success(null)
                }
            }
            "setE2ePreviewContext" -> {
                val args = call.arguments as? Map<*, *>
                val account = args?.get("account")
                val gateways = args?.get("gateways") as? List<*>
                val enabled = args?.get("enabled") as? Boolean
                val owner = args?.get("ownerLifetime") as? String
                val admission = args?.containsKey("terminal") == true
                val terminal = args?.get("terminal") as? Boolean
                val keys = setOf("account", "gateways", "enabled", "ownerLifetime")
                if (args?.keys != if (admission) keys + "terminal" else keys) {
                    result.error("invalid_preview_context", null, null)
                } else if ((account != null && (account !is String || account.isEmpty() || account.length > 200)) ||
                    gateways == null || gateways.size > 256 ||
                    gateways.any { it !is String || it.isEmpty() || it.length > 200 } || enabled == null ||
                    (admission && terminal == null) || !validOwnerLifetime(owner)) {
                    result.error("invalid_preview_context", null, null)
                } else {
                    var receipt: Map<String, Any?>? = null
                    val saved = synchronized(HermesPreviewPolicy.lock) {
                        val store = HermesPreviewScheduler.store(context)
                        val ownerLifetime = requireNotNull(owner)
                        val ownerAccount = account as? String
                        if (admission) {
                            val persist: (HermesPreviewStore) -> Boolean = {
                                it.admitOwner(ownerAccount, ownerLifetime, null, enabled, terminal == true)
                            }
                            val admitted = if (!enabled || terminal == true || store.accountChanges(ownerAccount) &&
                                !store.acceptsOwner(ownerAccount, ownerLifetime)) {
                                previewPrivacyChanged(persist)
                            } else persist(store)
                            if (admitted) {
                                receipt = mapOf("ownerLifetime" to ownerLifetime,
                                    "terminal" to terminal, "enabled" to enabled)
                            }
                            admitted
                        } else if (store.acceptsOwner(ownerAccount, ownerLifetime)) {
                            HermesPreviewScheduler.e2eContextChanged(context, ownerAccount,
                                gateways.filterIsInstance<String>(), enabled)
                        } else false
                    }
                    if (saved) result.success(receipt)
                    else result.error("preview_context_save_failed", null, null)
                }
            }
            "setPreviewAccount" -> {
                val args = call.arguments as? Map<*, *>
                val account = args?.get("account")
                if (args?.keys != setOf("account") || (account != null &&
                        (account !is String || account.isEmpty() || account.length > 200))) {
                    result.error("invalid_preview_account", null, null)
                } else {
                    val state = HermesPreviewScheduler.store(context)
                    val saved = synchronized(HermesPreviewPolicy.lock) {
                        if (state.accountChanges(account as? String)) {
                            HermesPreviewScheduler.privacyChanged(context) { it.setAccount(account as? String) }
                        } else state.setAccount(account as? String)
                    }
                    if (saved) result.success(null) else result.error("preview_account_save_failed", null, null)
                }
            }
            "setPreviewCredential" -> {
                val args = call.arguments as? Map<*, *>
                val gateway = args?.get("gatewayId") as? String
                val device = args?.get("deviceId") as? String
                val credential = args?.get("credential") as? String
                val expiry = args?.get("expiresAt") as? Number
                val origin = args?.get("relayOrigin") as? String
                val account = args?.get("account") as? String
                val owner = args?.get("ownerLifetime") as? String
                if (gateway == null || device == null || credential == null || expiry == null || origin == null) {
                    result.error("invalid_preview_credential", null, null)
                } else {
                    val saved = synchronized(HermesPreviewPolicy.lock) {
                        val store = HermesPreviewScheduler.store(context)
                        if (args?.containsKey("ownerLifetime") == true &&
                            (!validOwnerLifetime(owner) || account == null ||
                                !store.acceptsOwner(account, requireNotNull(owner)))) false
                        else store.set(HermesPreviewCredential(gateway, device, credential, expiry.toLong(), origin))
                    }
                    if (saved) result.success(null)
                    else result.error("preview_credential_save_failed", null, null)
                }
            }
            "clearPreviewCredential" -> {
                val args = call.arguments as? Map<*, *>
                val gateway = args?.get("gatewayId")
                if (gateway != null && gateway !is String) {
                    result.error("invalid_preview_gateway", null, null)
                } else if (applyPreviewClear(args, { HermesPreviewScheduler.store(context) }, ::previewPrivacyChanged)) {
                    result.success(null)
                } else result.error("preview_credential_clear_failed", null, null)
            }
            "setPreviewEnabled" -> {
                val args = call.arguments as? Map<*, *>
                val enabled = args?.get("enabled") as? Boolean
                val choice = args?.get("devicePreviewsEnabled")
                if (enabled == null || (choice != null && choice !is Boolean)) result.error("invalid_preview_enabled", null, null)
                else if (applyPreviewEnabled(args.orEmpty(), enabled,
                    { HermesPreviewScheduler.store(context) }, ::previewPrivacyChanged)) result.success(null)
                else result.error("preview_enabled_save_failed", null, null)
            }
            "currentInstallationId" -> currentInstallationId(result)
            "pendingSignals" -> result.success(
                HermesAndroidFcmNative.queue(context).pending().map(HermesSignal::platformMap),
            )
            "drainPreviewOutcomes" -> result.success(
                HermesPreviewScheduler.store(context).drainOutcomes() +
                    HermesWakeDiagnostics.drain(HermesDirectBoot.preferences(context)),
            )
            "drainPreviewRemintRequests" -> result.success(
                HermesPreviewScheduler.store(context).drainRemintRequests(),
            )
            "acknowledgeSignal" -> {
                val arguments = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                val signal = HermesSignalParser.parsePlatformMap(arguments)
                if (signal == null) result.error("invalid_signal", null, null)
                else {
                    when (HermesAndroidFcmNative.queue(context).acknowledge(signal)) {
                        HermesSignalAcknowledgeResult.PERSISTENCE_FAILED ->
                            result.error("signal_ack_failed", null, null)
                        HermesSignalAcknowledgeResult.ACKNOWLEDGED,
                        HermesSignalAcknowledgeResult.ALREADY_ABSENT -> result.success(null)
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        eventSink = events
        HermesAndroidFcmNative.setEventListener { event -> eventSink?.success(event) }
    }

    override fun onCancel(arguments: Any?) {
        HermesAndroidFcmNative.setEventListener(null)
        eventSink = null
    }

    private fun previewPrivacyChanged(mutation: (HermesPreviewStore) -> Boolean): Boolean =
        HermesPreviewScheduler.privacyChanged(context, mutation)

    private fun currentInstallationId(result: MethodChannel.Result) {
        HermesPushRegistration.currentInstallationId(context, result)
    }
}

internal class SharedPreferencesSignalStorage(
    private val preferences: SharedPreferences,
) : HermesSignalStorage {
    override fun load(): List<HermesSignal> {
        val encoded = preferences.getString("queue", null) ?: return emptyList()
        return try {
            val array = JSONArray(encoded)
            buildList {
                for (index in 0 until array.length()) {
                    val objectValue = array.optJSONObject(index) ?: continue
                    val map = buildMap<String, String> {
                        for (key in objectValue.keys()) {
                            put(key, objectValue.optString(key))
                        }
                    }
                    HermesSignalParser.parsePersistedMap(map)?.let(::add)
                }
            }
        } catch (error: RuntimeException) {
            emptyList()
        }
    }

    override fun save(signals: List<HermesSignal>): Boolean {
        val array = JSONArray()
        for (signal in signals) array.put(JSONObject(signal.persistedMap()))
        return preferences.edit().putString("queue", array.toString()).commit()
    }
}


internal object HermesNotificationStrings {
    private val fallbacks = mapOf(
        "new_message" to "New message",
        "needs_input" to "Needs your input",
        "channel_name" to "Hermes messages",
        "channel_description" to "Messages from your Hermes agents",
    )

    fun preferences(context: Context): SharedPreferences =
        context.getSharedPreferences("hermes_notification_strings", Context.MODE_PRIVATE)

    fun validate(value: Any?): Map<String, String>? {
        val map = value as? Map<*, *> ?: return null
        val mediaKeys = setOf("media_image", "media_video", "media_audio", "media_voice", "media_document")
        if (map.keys != fallbacks.keys && map.keys != fallbacks.keys + mediaKeys) return null
        return map.keys.associate { rawKey ->
            val key = rawKey as? String ?: return null
            val text = map[key] as? String ?: return null
            if (text.isBlank() || text.length > 120) return null
            key to text
        }
    }

    fun read(preferences: SharedPreferences, key: String): String =
        preferences.getString(key, null)
            ?.takeIf { it.isNotBlank() && it.length <= 120 }
            ?: fallbacks.getValue(key)

    fun store(preferences: SharedPreferences, strings: Map<String, String>): Boolean {
        val validated = validate(strings) ?: return false
        val editor = preferences.edit()
        for ((key, value) in validated) editor.putString(key, value)
        return editor.commit()
    }
}

private fun validOwnerLifetime(value: Any?): Boolean =
    value is String && value.length == 36 && value.all { it in "0123456789abcdef-" }

internal fun applyPreviewClear(
    args: Map<*, *>?,
    store: () -> HermesPreviewStore,
    privacyChanged: ((HermesPreviewStore) -> Boolean) -> Boolean,
): Boolean = synchronized(HermesPreviewPolicy.lock) {
    val owner = args?.get("ownerLifetime")
    val account = args?.get("account")
    val mutation: (HermesPreviewStore) -> Boolean = when {
        args?.get("departure") == true -> {
            val lifetime = owner as? String
            if ((owner != null && !validOwnerLifetime(owner)) || account !is String ||
                !store().shouldCloseOwner(account, lifetime)) return false
            { it.closeOwner(account, lifetime) }
        }
        else -> return privacyChanged { it.clear(args?.get("gatewayId") as? String) }
    }
    var saved = false
    privacyChanged { saved = mutation(it); saved }
    saved
}

internal fun applyPreviewEnabled(
    args: Map<*, *>,
    enabled: Boolean,
    store: () -> HermesPreviewStore,
    privacyChanged: ((HermesPreviewStore) -> Boolean) -> Boolean,
): Boolean = synchronized(HermesPreviewPolicy.lock) {
    val state = store()
    when (args["devicePreviewsEnabled"]) {
        false -> privacyChanged { it.setDeviceChoice(enabled = false, deviceEnabled = false) }
        true -> state.setDeviceChoice(enabled, deviceEnabled = true)
        else -> if (state.isEnabled() == enabled) true
            else if (enabled) state.setEnabled(true)
            else privacyChanged { it.setEnabled(false) }
    }
}
