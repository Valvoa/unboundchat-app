// SPDX-License-Identifier: MIT
package com.marko.unboundchat.browser

import org.json.JSONObject
import java.security.MessageDigest

/** Pure admission rules. Page observations can constrain, never grant approval. */
internal object BrowserActionContract {
    fun shouldReplaceSnapshotCache(value: JSONObject): Boolean = !value.optBoolean("isContinuation")

    fun actionsAvailable(featureSupported: Boolean): Boolean = featureSupported

    /** Every reply is one JSON text: a bare string result would reach Dart unquoted. */
    fun replyJson(value: Any?): String = when (value) {
        null, JSONObject.NULL -> "null"
        is String -> JSONObject.quote(value)
        else -> value.toString()
    }

    val methods = setOf("snapshot", "extract", "classifyEffect", "getImages", "annotations", "errors", "waitFor", "waitStable", "coordinateRef", "act")

    fun reject(document: String?, input: JSONObject, node: JSONObject?, effect: JSONObject?): String? {
        if (document == null || input.optString("doc") != document || node == null || input.optString("ref") != node.optString("ref")) return "STALE_REF"
        val expect = input.optJSONObject("expect")
        if (expect != null && (expect.has("name") && expect.optString("name") != node.optString("name") ||
                expect.has("role") && expect.optString("role") != node.optString("role"))) return "STALE_REF"
        if (node.optBoolean("opaque") || !node.optBoolean("nativeMainFrame", true)) return "FRAME_UNAVAILABLE"
        val key = input.optString("key")
        val editsField = input.optString("action") in setOf("fill", "type") ||
            input.optString("action") == "press" && (key in setOf("Backspace", "Delete", "Space") || key.codePointCount(0, key.length) == 1)
        if (editsField &&
            !node.isNull("sensitive") && node.optString("sensitive").isNotEmpty() && node.optString("sensitive") != "personal") return "NEEDS_USER"
        if (effect?.optString("code") == "INVALID") return "INVALID"
        val approval = input.optJSONObject("approvedSubmit")
        val transmit = effect?.optString("effect") == "transmit" && effect.optString("method") == "post"
        if (transmit && approval == null) return "NEEDS_USER"
        if (approval != null) {
            if (effect == null || approval.optString("url") != effect.optString("action_url") ||
                approval.optString("method") != effect.optString("method") ||
                approval.optString("enctype") != effect.optString("enctype").substringBefore(';') ||
                approval.optString("digest") != digest(effect.optString("payload_json", effect.optJSONArray("payload_fields")?.toString() ?: "[]"))) return "STALE_REF"
        }
        return null
    }

    // Capture the key before act expands a focused target into its retained ref.
    fun effectKey(args: JSONObject): String = "${args.optString("ref")}:${args.optString("action")}:${args.optString("key")}"

    fun effectForAct(args: JSONObject, node: JSONObject?, effects: Map<String, JSONObject>): JSONObject? {
        val key = effectKey(args)
        if (!args.has("ref") && node != null) args.put("ref", node.getString("ref"))
        return effects[key]
    }

    private fun digest(value: String): String = MessageDigest.getInstance("SHA-256")
        .digest(value.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
}

/** One completion wins, including Stop, a deadline, navigation and a late reply. */
internal class BrowserReplyOwner(val id: String = "", val document: String = "") {
    fun accepts(replyId: String, replyDocument: String, mainFrame: Boolean): Boolean =
        !settled && mainFrame && replyId == id && replyDocument == document
    // An empty document belongs to a queued call that has never dispatched.
    fun displacedBy(nextDocument: String): Boolean =
        document.isNotEmpty() && document != nextDocument
    private var inputDispatched = false
    fun recordInputDispatch() {
        if (!settled && document.isNotEmpty()) inputDispatched = true
    }
    fun receiveInput(replyId: String, replyDocument: String, mainFrame: Boolean,
                     sequence: Any?, expectedSequence: Long, method: String, action: String): Boolean {
        if (sequence !is Int && sequence !is Long) return false
        val exactSequence = (sequence as Number).toLong()
        if (inputDispatched || document.isEmpty() || !accepts(replyId, replyDocument, mainFrame) ||
            exactSequence <= 0 || exactSequence != expectedSequence || method != "act" ||
            action !in setOf("click", "press", "fill", "type")) return false
        recordInputDispatch()
        return true
    }
    fun awaitsNavigation(code: String): Boolean =
        !settled && inputDispatched && code == "TIMEOUT"
    // Observation, not a claim that the page proved causality. Sending the
    // script alone is insufficient: its target/safety checks may still refuse.
    fun navigationResult(nextDocument: String, url: String): JSONObject? {
        if (settled || !inputDispatched || !displacedBy(nextDocument)) return null
        return JSONObject().put("ok", true).put("code", "OK")
            .put("beforeRev", 0).put("afterRev", 0).put("doc", nextDocument)
            .put("url", url).put("navigated", true).put("changedRefs", org.json.JSONArray())
    }
    var settled = false
        private set
    fun settle(): Boolean {
        if (settled) return false
        settled = true
        return true
    }
}

/** One active renderer command, plus a bounded FIFO of waiting owners. */
internal class BrowserCallQueue<T>(private val limit: Int = 32) {
    var active: T? = null
        private set
    private val waiting = java.util.ArrayDeque<T>()
    fun offer(value: T): Boolean {
        if (active == null) active = value
        else {
            if (waiting.size >= limit) return false
            waiting.addLast(value)
        }
        return true
    }
    fun remove(value: T): Boolean {
        if (active !== value) { waiting.remove(value); return false }
        active = waiting.pollFirst()
        return true
    }
    fun find(predicate: (T) -> Boolean): T? = active?.takeIf(predicate) ?: waiting.firstOrNull(predicate)
    fun drain(): List<T> {
        val result = listOfNotNull(active) + waiting.toList()
        active = null
        waiting.clear()
        return result
    }
}
