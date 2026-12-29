// SPDX-License-Identifier: MIT
package com.marko.unboundchat.browser

import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import com.pichillilorenzo.flutter_inappwebview_android.InAppWebViewFlutterPlugin
import com.pichillilorenzo.flutter_inappwebview_android.headless_in_app_webview.HeadlessInAppWebViewManager
import com.pichillilorenzo.flutter_inappwebview_android.headless_in_app_webview.HeadlessInAppWebView
import com.pichillilorenzo.flutter_inappwebview_android.webview.in_app_webview.FlutterWebView
import io.flutter.embedding.engine.mutatorsstack.FlutterMutatorView
import io.flutter.plugin.platform.PlatformViewWrapper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Uses the plugin's supported no-Activity construction path for headless views. */
internal class RetainedHeadlessWebViewManager(
    private val webPlugin: InAppWebViewFlutterPlugin,
) : HeadlessInAppWebViewManager(webPlugin) {
    private val main = Handler(Looper.getMainLooper())
    private var pendingAttach: Runnable? = null
    private val codeOwners = linkedMapOf<String, CodeSandboxWebViewOwner>()

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method !in setOf("ownCodeSandbox", "retireCodeSandbox")) {
            super.onMethodCall(call, result)
            return
        }
        try {
            val id = requireNotNull(call.argument<String>("id"))
            if (call.method == "ownCodeSandbox") {
                // Keep only a bounded receipt cache; live owners are never evicted.
                codeOwners.entries.filter { it.value.retired }.dropLast(127)
                    .forEach { codeOwners.remove(it.key) }
                codeOwners.getOrPut(id) { CodeSandboxWebViewOwner() }
                result.success(true)
            } else {
                val owner = checkNotNull(codeOwners[id])
                if (call.argument<Boolean>("force") == true) owner.retire(force = true)
                owner.observe(
                    onError = { result.error("bounded_operation_failed", it.javaClass.simpleName, null) },
                    onRetired = { result.success(it) },
                )
            }
        } catch (error: Exception) {
            // Dart owns the structured exported event; no exception message/content.
            result.error("bounded_operation_failed", error.javaClass.simpleName, null)
        }
    }

    override fun run(id: String, params: HashMap<String, Any>) {
        val owner = codeOwners[id]
        // Retirement of a reserved owner also fences a late startup request.
        if (owner?.retired == true) return
        // Headless views may later become visible keep-alive views. Giving them
        // an Activity Context would retain that Activity after engine detach.
        // Restore the UI host before preparing its optional screenshot parent.
        val host = webPlugin.activity
        webPlugin.activity = null
        try {
            if (owner == null) {
                super.run(id, params)
            } else {
                val view = FlutterWebView(webPlugin, webPlugin.applicationContext, id, params)
                val headless = object : HeadlessInAppWebView(webPlugin, id, view) {
                    override fun dispose() = owner.beginDisposal { super.dispose() }
                }
                owner.attach(CodeSandboxNativeWebView(headless, view))
                webViews[id] = headless
                headless.prepare(params)
                headless.onWebViewCreated()
                view.makeInitialLoad(params)
            }
        } finally {
            webPlugin.activity = host
        }
        if (host != null) webViews[id]?.prepare(params)
    }

    override fun dispose() {
        // Engine teardown cannot leave callback-dependent code views behind.
        codeOwners.values.forEach { it.retire(force = true) }
        codeOwners.clear()
        super.dispose()
    }

    fun detachViews() {
        pendingAttach?.let(main::removeCallbacks)
        pendingAttach = null
        retainedViews().forEach { view ->
            val root = view.view ?: return@forEach
            if (RetainedViewHosting.releasedOnHostLoss(placementOf(root))) {
                (root.parent as ViewGroup).removeView(root)
            }
        }
    }

    fun attachViews(host: Activity) {
        // FlutterFragmentActivity attaches plugins while it restores its
        // fragment, before setContentView, so the screenshot parent appears one
        // main-loop turn later. Detach cancels the turn, so no host outlives it.
        pendingAttach?.let(main::removeCallbacks)
        val attach = Runnable {
            pendingAttach = null
            if (webPlugin.activity === host) prepareHeadlessViews()
        }
        pendingAttach = attach
        main.post(attach)
    }

    private fun prepareHeadlessViews() {
        webViews.values.filterNotNull().forEach { headless ->
            val root = headless.flutterWebView?.view ?: return@forEach
            val gain = RetainedViewHosting.onHostGain(placementOf(root), headless = true)
            if (gain != RetainedViewHosting.HostGain.PREPARE) return@forEach
            val size = headless.size?.toMap() ?: return@forEach
            headless.prepare(mapOf("initialSize" to size))
        }
    }

    // Hybrid composition (also HC++) and texture-layer composition both keep
    // the embedded view in an engine-owned wrapper that survives host changes.
    private fun placementOf(root: View): RetainedViewPlacement = when (root.parent) {
        null -> RetainedViewPlacement.DETACHED
        is FlutterMutatorView, is PlatformViewWrapper -> RetainedViewPlacement.PLATFORM_VIEW
        else -> RetainedViewPlacement.HOST_TREE
    }

    private fun retainedViews(): List<FlutterWebView> =
        (webViews.values.mapNotNull { it?.flutterWebView } +
            webPlugin.inAppWebViewManager?.keepAliveWebViews?.values.orEmpty())
            .filterNotNull().distinct()
}
