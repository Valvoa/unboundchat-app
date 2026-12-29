// SPDX-License-Identifier: MIT
package com.marko.unboundchat.browser

import com.pichillilorenzo.flutter_inappwebview_android.InAppWebViewFlutterPlugin
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding

/** Every engine gets the same channel and exact-engine teardown. */
class BrowserActionRegistration private constructor(private val engine: FlutterEngine) : FlutterPlugin, ActivityAware {
    private var headless: RetainedHeadlessWebViewManager? = null
    private var channel: AndroidBrowserActionChannel? = null
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val webPlugin = engine.plugins.get(InAppWebViewFlutterPlugin::class.java)
            as? InAppWebViewFlutterPlugin
        if (webPlugin != null) {
            webPlugin.headlessInAppWebViewManager?.let { original ->
                check(original.webViews.isEmpty())
                original.dispose()
            }
            headless = RetainedHeadlessWebViewManager(webPlugin)
            webPlugin.headlessInAppWebViewManager = headless
        }
        channel = AndroidBrowserActionChannel(engine)
    }
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.dispose()
        channel = null
        headless = null // The inappwebview engine plugin owns manager disposal.
    }
    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        headless?.attachViews(binding.activity)
    }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        onAttachedToActivity(binding)
    }
    override fun onDetachedFromActivityForConfigChanges() {
        onDetachedFromActivity()
    }
    override fun onDetachedFromActivity() {
        headless?.detachViews()
    }
    companion object {
        fun register(engine: FlutterEngine) {
            if (!engine.plugins.has(BrowserActionRegistration::class.java)) {
                engine.plugins.add(BrowserActionRegistration(engine))
            }
        }
        fun unregister(engine: FlutterEngine) {
            engine.plugins.remove(BrowserActionRegistration::class.java)
        }
    }
}
