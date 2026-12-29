// SPDX-License-Identifier: MIT
package com.marko.unboundchat.browser

import android.view.ViewGroup
import android.webkit.WebView
import android.webkit.WebViewClient
import android.webkit.RenderProcessGoneDetail
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import com.pichillilorenzo.flutter_inappwebview_android.headless_in_app_webview.HeadlessInAppWebView
import com.pichillilorenzo.flutter_inappwebview_android.webview.in_app_webview.FlutterWebView

internal class CodeSandboxNativeWebView(
    headless: HeadlessInAppWebView,
    flutterView: FlutterWebView,
) : CodeSandboxWebViewOwner.View {
    private var headless: HeadlessInAppWebView? = headless
    private var flutterView: FlutterWebView? = flutterView
    private var webView: WebView? = checkNotNull(flutterView.webView)
    private var root = flutterView.view

    override fun awaitBlank(onFinished: () -> Unit) {
        webView?.webViewClient = object : WebViewClient() {
            override fun onPageFinished(view: WebView, url: String) {
                onFinished()
            }
            override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean = true
        }
    }

    override fun terminateRenderer(): String {
        val view = checkNotNull(webView)
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.GET_WEB_VIEW_RENDERER) ||
            !WebViewFeature.isFeatureSupported(WebViewFeature.WEB_VIEW_RENDERER_TERMINATE)) {
            return "unavailable"
        }
        val renderer = WebViewCompat.getWebViewRenderProcess(view) ?: return "not_running"
        // Android may share this process with other views. Its renderer-gone
        // callbacks must handle that loss; no process id or app process is killed.
        return if (renderer.terminate()) "terminated" else "refused"
    }

    override fun removeFromParent() {
        root?.let { (it.parent as? ViewGroup)?.removeView(it) }
        webView?.let { (it.parent as? ViewGroup)?.removeView(it) }
        // Startup can time out before the plugin marks its Dart view running.
        // Native ownership still closes delegates and plugin-manager references.
        headless?.dispose()
    }

    override fun destroy() {
        val view = checkNotNull(webView)
        // A late blank completion must not destroy a retired view a second time.
        view.webViewClient = object : WebViewClient() {
            override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean = true
        }
        view.destroy()
    }

    override fun dropReferences() {
        flutterView?.webView = null
        headless?.flutterWebView = null
        headless = null
        flutterView = null
        root = null
        webView = null
    }
}
