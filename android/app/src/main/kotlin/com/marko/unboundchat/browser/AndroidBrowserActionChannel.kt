// SPDX-License-Identifier: MIT
package com.marko.unboundchat.browser

import android.os.Handler
import android.os.Looper
import android.webkit.WebView
import androidx.webkit.JavaScriptExecutionException
import androidx.webkit.JavaScriptExecutionWorld
import androidx.webkit.JavaScriptReplyProxy
import androidx.webkit.ScriptHandler
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import androidx.webkit.WebViewOutcomeReceiver
import com.pichillilorenzo.flutter_inappwebview_android.InAppWebViewFlutterPlugin
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/** Uses public plugin manager fields, with no reflection or second WebView. */
class AndroidBrowserActionChannel(private val engine: FlutterEngine) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "unboundchat/android_browser_actions")
    private val handler = Handler(Looper.getMainLooper())
    private val sessions = mutableMapOf<String, Session>()

    init { channel.setMethodCallHandler(this) }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        var stage = "arguments"
        try {
            val id = requireNotNull(call.argument<String>("session"))
            when (call.method) {
                "bind" -> {
                    stage = "bind_feature"
                    check(!sessions.containsKey(id))
                    if (!BrowserActionContract.actionsAvailable(WebViewFeature.isFeatureSupported(WebViewFeature.JS_INJECTION_IN_FRAME_AND_WORLD))) {
                        result.success(false)
                        return
                    }
                    stage = "bind_view"
                    val plugin = engine.plugins.get(InAppWebViewFlutterPlugin::class.java) as? InAppWebViewFlutterPlugin
                    // The plugin's public headless manager is keyed by HeadlessInAppWebView.id.
                    // Retain this exact view through its transfer to a visible keep-alive widget.
                    val viewId = requireNotNull(call.argument<String>("view"))
                    val view = plugin?.headlessInAppWebViewManager?.webViews?.get(viewId)?.flutterWebView?.webView as? WebView
                    checkNotNull(view)
                    stage = "bind_world"
                    val session = Session(view, requireNotNull(call.argument("key")))
                    sessions[id] = session
                    stage = "bind_install"
                    try { session.install(requireNotNull(call.argument("script"))) }
                    catch (error: Exception) {
                        // Do not leave a half-installed world available after bind fails.
                        sessions.remove(id)
                        session.close()
                        throw error
                    }
                    result.success(true)
                }
                "call" -> {
                    stage = "call"
                    val session = sessions[id]
                    if (session == null) {
                        result.error("browser_native_session_missing", null, null)
                        return
                    }
                    val method = requireNotNull(call.argument<String>("method"))
                    require(method in BrowserActionContract.methods)
                    val args = JSONObject(call.argument<Map<String, Any?>>("args") ?: emptyMap<String, Any?>())
                    session.call(method, args, requireNotNull(call.argument("operation")),
                        requireNotNull(call.argument<Number>("deadlineMs")).toLong(), result)
                }
                "probe" -> {
                    stage = "probe"
                    val session = sessions[id]
                    if (session == null) {
                        result.error("browser_native_session_missing", null, null)
                        return
                    }
                    session.probe(result)
                }
                "cancel" -> {
                    stage = "cancel"
                    sessions[id]?.cancel(requireNotNull(call.argument("operation")))
                    result.success(null)
                }
                "close" -> {
                    stage = "close"
                    sessions.remove(id)?.close()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (error: Exception) {
            // No exception message: it can contain a URL or action payload.
            result.error(
                if (error is IllegalArgumentException) "browser_native_invalid_request"
                else "browser_native_boundary_unavailable",
                null, mapOf("stage" to stage, "nativeType" to error.javaClass.simpleName,
                    "nativeReason" to "platform_unclassified"))
        }
    }

    fun dispose() {
        sessions.values.toList().forEach { it.close() }
        sessions.clear()
        channel.setMethodCallHandler(null)
    }

    private inner class Session(val view: WebView, val key: String) {
        val world: JavaScriptExecutionWorld = WebViewCompat.getExecutionWorld(view, "unboundchat-agent-${UUID.randomUUID()}")
        val listener = "UBNative${UUID.randomUUID().toString().replace("-", "")}"
        var scriptHandler: ScriptHandler? = null
        var reply: JavaScriptReplyProxy? = null
        var document: String? = null
        var active: JSONObject? = null
        var scroll: JSONObject? = null
        var closed = false
        var nextSequence = 0L
        val queue = BrowserCallQueue<Pending>()
        val pending: Pending? get() = queue.active
        val nodes = mutableMapOf<String, JSONObject>()
        val effects = mutableMapOf<String, JSONObject>()

        fun install(script: String) {
            WebViewCompat.addWebMessageListener(view, listener, setOf("*"), world) { _, message, _, mainFrame, originatingReply ->
                if (!mainFrame || closed) return@addWebMessageListener
                try {
                    val data = JSONObject(requireNotNull(message.data))
                    if (data.optString("kind") == "ready") {
                        val next = data.getString("doc")
                        val displaced = pending?.takeIf { it.owner.displacedBy(next) }
                        if (document != next) {
                            active = null
                            scroll = null
                            nodes.clear()
                            effects.clear()
                        }
                        document = next
                        reply = originatingReply
                        displaced?.let {
                            // Document-start in this private main-frame world is a
                            // committed replacement, not merely a requested URL.
                            val navigation = it.owner.navigationResult(next, data.getString("url"))
                            if (navigation != null) it.finish(navigation)
                            else it.finishError("browser_native_document_changed", advance = false)
                        }
                        pending?.let { if (!it.dispatched) dispatch(it) }
                    } else {
                        val owner = pending ?: return@addWebMessageListener
                        if (!owner.owner.accepts(data.optString("id"), data.optString("doc"), mainFrame)) return@addWebMessageListener
                        if (data.optString("kind") == "input") {
                            owner.owner.receiveInput(data.optString("id"), data.optString("doc"), mainFrame,
                                data.opt("sequence"), owner.sequence, owner.method, owner.args.optString("action"))
                            return@addWebMessageListener
                        }
                        if (data.has("error")) owner.finishError(owner.executionFailureCode(), nativeReason = "promise_rejected")
                        else {
                            val value = data.opt("result")
                            if (owner.method == "snapshot" && value is JSONObject && value.optString("doc") == document && BrowserActionContract.shouldReplaceSnapshotCache(value)) {
                                nodes.clear()
                                effects.clear()
                                active = value.optJSONObject("nativeActive")
                                scroll = value.optJSONObject("nativeScroll")
                                val entries = value.optJSONArray("nodes") ?: JSONArray()
                                for (i in 0 until entries.length()) {
                                    val node = entries.getJSONObject(i)
                                    nodes[node.getString("ref")] = node
                                }
                            }
                            if (owner.method == "classifyEffect" && value is JSONObject) {
                                effects[BrowserActionContract.effectKey(owner.args)] = value
                            }
                            // A page-level settle deadline can precede a slow
                            // commit. Keep a dispatched uncertain input owned
                            // until navigation or the existing overall deadline.
                            if (!(owner.method == "act" && value is JSONObject &&
                                    owner.owner.awaitsNavigation(value.optString("code")))) {
                                owner.finish(value)
                            }
                        }
                    }
                } catch (error: Exception) {
                    pending?.finishError("browser_native_reply_invalid")
                }
            }
            // Only this world receives this object. The page cannot send an acknowledgement.
            val ready = ";$listener.postMessage(JSON.stringify({kind:'ready',doc:window[${JSONObject.quote(key)}].documentIdentity().doc,url:location.href}));"
            scriptHandler = WebViewCompat.addJavaScriptOnEvent(view, script + ready,
                WebViewCompat.INJECTION_EVENT_DOCUMENT_START, setOf("*"), world)
        }

        fun call(method: String, args: JSONObject, operation: String, deadlineMs: Long, result: MethodChannel.Result) {
            check(!closed)
            require(deadlineMs in 1..25000)
            val owner = Pending(method, args, operation, result)
            if (!queue.offer(owner)) {
                result.error("browser_native_queue_full", null, null)
                return
            }
            // The overall deadline includes time spent waiting behind a dialog.
            handler.postDelayed(owner.deadline, deadlineMs)
            if (pending === owner) dispatch(owner)
        }

        fun dispatch(owner: Pending) {
            if (closed || owner.owner.settled || owner.dispatched) return
            val method = owner.method
            val args = owner.args
            val source = reply
            if (source == null) {
                // Binding precedes document-start injection. Keep this owner queued
                // until ready (or its existing overall deadline/close), never replay it.
                return
            }
            val currentDoc = checkNotNull(document)
            owner.document = currentDoc
            owner.owner = BrowserReplyOwner(owner.id, currentDoc)
            owner.dispatched = true
            if (method == "act") {
                val node = if (args.has("ref")) nodes[args.optString("ref")] else when (args.optString("action")) {
                    "press" -> active?.also { args.put("nativeActive", true) }
                    "scroll" -> scroll?.also { args.put("nativeScroll", true); args.put("page", true) }
                    else -> null
                }
                val effect = BrowserActionContract.effectForAct(args, node, effects)
                val rejected = BrowserActionContract.reject(document, args, node, effect)
                if (rejected != null) {
                    owner.finish(outcome(rejected))
                    return
                }
                owner.sequence = ++nextSequence
                args.put("nativeSequence", owner.sequence)
                args.put("nativeFence", JSONObject().put("node", node).put("effect", effect))
            }
            // The callback can only be invoked by the private action code after
            // its final guards. Executing this wrapper is not an input receipt.
            val inputReceipt = "()=> $listener.postMessage(JSON.stringify({kind:'input',id:${JSONObject.quote(owner.id)},doc:${JSONObject.quote(currentDoc)},sequence:${owner.sequence}}))"
            val expression = if (method == "act")
                "window[${JSONObject.quote(key)}].act(Object.assign($args,{nativeDispatch:$inputReceipt}))"
                else "window[${JSONObject.quote(key)}].$method($args)"
            val script = "void Promise.resolve().then(()=> $expression).then(result=>$listener.postMessage(JSON.stringify({id:${JSONObject.quote(owner.id)},doc:${JSONObject.quote(currentDoc)},result})),()=> $listener.postMessage(JSON.stringify({id:${JSONObject.quote(owner.id)},doc:${JSONObject.quote(currentDoc)},error:true})));"
            // Always provide both native result/error receivers. The result merely confirms
            // dispatch; the separate world message carries the awaited Promise result.
            try {
                source.executeJavaScript(script, object : WebViewOutcomeReceiver<String, JavaScriptExecutionException> {
                    override fun onResult(value: String) { /* Await the owned world acknowledgement. */ }
                    override fun onError(error: JavaScriptExecutionException) { owner.finishError(owner.executionFailureCode(), nativeReason = "execution_callback") }
                })
            } catch (error: Exception) {
                owner.finishError(owner.executionFailureCode(), nativeReason = "execution_throw")
            }
        }

        fun outcome(code: String) = JSONObject().put("code", code).put("ok", false)
            .put("beforeRev", 0).put("afterRev", 0).put("url", view.url ?: "https://invalid.invalid/")
            .put("doc", document).put("navigated", false).put("changedRefs", JSONArray())

        fun close() {
            if (closed) return
            closed = true
            queue.drain().forEach { it.finishError("browser_native_cancelled", advance = false) }
            reply?.executeJavaScript("window[${JSONObject.quote(key)}].nativeRetire()",
                object : WebViewOutcomeReceiver<String, JavaScriptExecutionException> {
                    override fun onResult(value: String) { /* View destruction joins retirement. */ }
                    override fun onError(error: JavaScriptExecutionException) {
                        // Dart still owns and destroys the exact view before releasing its lease.
                        view.stopLoading()
                    }
                })
            reply = null
            document = null
            nodes.clear()
            effects.clear()
            scriptHandler?.remove()
            WebViewCompat.removeWebMessageListener(view, world, listener)
        }

        // Outside the action queue: an unresolved page Promise is not a dead
        // renderer. This runs only a constant in the same private world.
        fun probe(result: MethodChannel.Result) {
            val source = reply
            if (closed || source == null) {
                result.success(false)
                return
            }
            source.executeJavaScript("true",
                object : WebViewOutcomeReceiver<String, JavaScriptExecutionException> {
                    override fun onResult(value: String) { result.success(!closed && value == "true") }
                    override fun onError(error: JavaScriptExecutionException) {
                        result.error("browser_native_boundary_unavailable", null, null)
                    }
                })
        }

        fun cancel(operation: String) {
            queue.find { it.id == operation }?.timeout()
        }

        inner class Pending(val method: String, val args: JSONObject, val id: String, val result: MethodChannel.Result) {
            var document = ""
            var sequence = 0L
            var dispatched = false
            var owner = BrowserReplyOwner(id, document)
            val deadline = Runnable { timeout() }
            // A failed read has no external action whose effect is uncertain.
            fun executionFailureCode() = if (method == "act") "browser_native_action_unknown" else "browser_native_failure"
            fun timeout() {
                if (owner.settled) return
                if (method == "act" && dispatched) {
                    // Revoke the old fence before later queued calls. Page-owned dialog
                    // handlers may still finish; the original effect remains uncertain.
                    try {
                        reply?.executeJavaScript("window[${JSONObject.quote(key)}].nativeCancel($sequence)",
                            object : WebViewOutcomeReceiver<String, JavaScriptExecutionException> {
                                override fun onResult(value: String) { /* Original call is already unknown. */ }
                                override fun onError(error: JavaScriptExecutionException) {
                                    finishError("browser_native_action_unknown")
                                }
                            })
                    } catch (error: Exception) {
                        finishError("browser_native_action_unknown")
                        return
                    }
                }
                finishError("browser_native_action_timeout")
            }
            fun release(advance: Boolean): Boolean {
                if (!owner.settle()) return false
                handler.removeCallbacks(deadline)
                val wasActive = queue.remove(this)
                if (advance && wasActive) pending?.let { dispatch(it) }
                return true
            }
            fun finish(value: Any?) {
                if (!release(true)) return
                result.success(BrowserActionContract.replyJson(value))
            }
            fun finishError(code: String, advance: Boolean = true, nativeReason: String? = null) {
                if (!release(advance)) return
                result.error(code, null, nativeReason?.let { mapOf("nativeReason" to it) })
            }
        }
    }
}
