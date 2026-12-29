// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import java.net.URI

internal data class HermesPreviewCredential(
    val gatewayId: String,
    val deviceId: String,
    val credential: String,
    val expiresAt: Long,
    val relayOrigin: String,
)

internal data class HermesPreviewJob(
    val signal: HermesSignal, val generation: String, val receivedAt: Long,
)
internal data class HermesPreview(
    val eventId: String,
    val eventClass: String,
    val title: String,
    val sender: String,
    val text: String?,
    val mediaKind: String?,
)

internal object HermesPreviewPolicy {
    val lock = Any()
    fun generationAfter(current: String, previous: Any?, next: Any?): String =
        if (previous == next) current else java.util.UUID.randomUUID().toString()
    /** Strict local-channel envelope; no extra keys can silently acquire meaning. */
    fun localPreview(value: Any?): Pair<HermesSignal, HermesPreview>? {
        val args = value as? Map<*, *> ?: return null
        val required = setOf("gatewayId", "channelId", "eventId", "eventClass", "title", "sender")
        if (!args.keys.containsAll(required) || args.keys.any { it !is String || it !in required + setOf("text", "mediaKind") }) return null
        fun id(key: String): String? = (args[key] as? String)?.takeIf {
            it.isNotEmpty() && it.codePointCount(0, it.length) <= 200
        }
        val gateway = id("gatewayId") ?: return null
        val channel = id("channelId") ?: return null
        val event = id("eventId") ?: return null
        val eventClass = args["eventClass"] as? String ?: return null
        val title = args["title"] as? String ?: return null
        val sender = args["sender"] as? String ?: return null
        if (args["text"] != null && args["text"] !is String) return null
        if (args["mediaKind"] != null && args["mediaKind"] !is String) return null
        val preview = HermesPreview(event, eventClass, title, sender,
            args["text"] as? String, args["mediaKind"] as? String)
        val signal = HermesSignal(HermesSignalKind.WAKE, "unbound_relay_event", gateway, channel, event, 0, eventClass)
        return if (validPreview(preview, signal)) signal to preview else null
    }

    fun sanitize(value: String, maxCodePoints: Int, fallback: String): String {
        require(maxCodePoints > 0)
        val clean = StringBuilder()
        var space = false
        var offset = 0
        while (offset < value.length) {
            val code = value.codePointAt(offset)
            offset += Character.charCount(code)
            // Preserve word breaks before stripping controls, including the C1 next-line.
            if (Character.isWhitespace(code) || Character.isSpaceChar(code) || code == 0x85) {
                space = clean.isNotEmpty()
            } else if (code !in 0..31 && code !in 127..159 &&
                Character.getType(code) != Character.FORMAT.toInt()) {
                if (space) clean.append(' ')
                clean.appendCodePoint(code)
                space = false
            }
        }
        if (clean.isEmpty()) return fallback
        val result = clean.toString()
        val count = result.codePointCount(0, result.length)
        return result.substring(0, result.offsetByCodePoints(0, minOf(count, maxCodePoints))).trimEnd()
    }

    // A clock rollback is uncertain too; keep the generic alert rather than revive stale work.
    fun isFresh(receivedAt: Long, now: Long): Boolean =
        receivedAt >= 0 && now >= receivedAt && now - receivedAt <= 10 * 60 * 1000L
    fun isNewer(cursor: Long, previous: Long?): Boolean = previous == null || cursor > previous
    fun validCredential(value: HermesPreviewCredential, origin: String, now: Long): Boolean {
        val uri = try { URI(value.relayOrigin) } catch (error: java.net.URISyntaxException) {
            return false // Invalid origin leaves the generic alert in place.
        }
        return value.relayOrigin == origin && uri.scheme == "https" &&
            uri.host != null && uri.rawUserInfo == null && uri.rawQuery == null &&
            uri.rawFragment == null && uri.rawPath.isEmpty() &&
            value.gatewayId.isNotEmpty() && value.deviceId.isNotEmpty() &&
            value.gatewayId.length <= 400 && value.deviceId.length <= 400 &&
            value.credential.length in 1..512 &&
            value.credential.all { it.code in 33..126 } && value.expiresAt > now
    }

    fun validPreview(preview: HermesPreview, signal: HermesSignal): Boolean =
        preview.eventId == signal.eventId &&
            preview.eventClass in setOf("final", "needs_input") &&
            (signal.eventClass == null || signal.eventClass == preview.eventClass) &&
            preview.title.codePointCount(0, preview.title.length) <= 80 &&
            preview.sender.codePointCount(0, preview.sender.length) <= 40 &&
            (preview.text == null || preview.text.codePointCount(0, preview.text.length) <= 160) &&
            (preview.mediaKind == null || preview.mediaKind in
                setOf("image", "video", "audio", "voice", "document"))
}

internal object HermesPreviewDelivery {
    // One event per conversation, never message content. Both preview paths share it.
    private val shown = mutableMapOf<String, String?>()
    fun wasShown(signal: HermesSignal): Boolean = synchronized(HermesPreviewPolicy.lock) {
        shown[notificationTagFor(signal)] == signal.eventId
    }
    fun clearShown() = synchronized(HermesPreviewPolicy.lock) { shown.clear() }
    fun markShown(signal: HermesSignal) = synchronized(HermesPreviewPolicy.lock) {
        shown[notificationTagFor(signal)] = signal.eventId
    }

    // The user's swipe is final for that event: a racing or coalesced update for
    // it must never re-post. Newer events of the conversation may still alert.
    private val dismissed = object : LinkedHashMap<String, HermesSignal>() {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, HermesSignal>?) = size > 200
    }
    // Mailbox cursors restart on rotation and are untrusted hints. Remember
    // exact swipes rather than allowing a high hint to suppress future epochs.
    private val dismissedE2e = object : LinkedHashMap<String, Boolean>() {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Boolean>?) = size > 200
    }
    private fun e2eDismissalKey(signal: HermesSignal) = "${notificationTagFor(signal)}:${signal.eventId}"
    fun markDismissed(signal: HermesSignal) = synchronized(HermesPreviewPolicy.lock) {
        if (HermesE2eWake.fromSignal(signal) != null) {
            dismissedE2e[e2eDismissalKey(signal)] = true
            return@synchronized
        }
        val key = notificationTagFor(signal)
        val previous = dismissed[key]
        if (previous == null || !isNewerThan(previous, signal)) dismissed[key] = signal
    }
    fun wasDismissed(signal: HermesSignal): Boolean = synchronized(HermesPreviewPolicy.lock) {
        if (HermesE2eWake.fromSignal(signal) != null) return dismissedE2e.containsKey(e2eDismissalKey(signal))
        val record = dismissed[notificationTagFor(signal)] ?: return false
        !isNewerThan(signal, record)
    }
    internal fun clearDismissedForTest() = synchronized(HermesPreviewPolicy.lock) {
        dismissed.clear()
        dismissedE2e.clear()
    }
    private fun isNewerThan(signal: HermesSignal, other: HermesSignal): Boolean {
        if (signal.eventId == other.eventId) return false
        val cursor = signal.cursor ?: return false
        val otherCursor = other.cursor ?: return false
        return cursor > otherCursor
    }

    fun publish(signal: HermesSignal, preview: HermesPreview,
        allowed: () -> Boolean, notifier: HermesPreviewNotifications, settled: () -> Unit = {}): () -> Unit {
        synchronized(HermesPreviewPolicy.lock) {
            if (!allowed() || !HermesPreviewPolicy.validPreview(preview, signal) || wasDismissed(signal)) {
                settled(); return {}
            }
        }
        var submitted = false
        return notifier.whenReady(signal, allowed, {
            // Every guard is re-run at release time: a coalesced update may be
            // published up to a window later than the readiness check.
            submitted = true
            notifier.throttle(signal, {
                synchronized(HermesPreviewPolicy.lock) {
                    synchronized(HermesAppVisibility) {
                        if (allowed() && !wasDismissed(signal) && !notifier.isForeground() &&
                            notifier.exists(signal)) {
                            notifier.replace(signal, preview)
                        }
                    }
                }
            }, settled)
        }, { if (!submitted) settled() })
    }

    fun deliver(signal: HermesSignal, newest: (HermesSignal) -> Boolean,
        generic: () -> Unit, schedule: () -> Unit) {
        if (!newest(signal)) return
        generic()
        schedule()
    }
}

/** Bounded, replaceable wait for Android's asynchronous notification publication. */
internal class HermesPreviewReadiness(
    private val clock: () -> Long,
    private val schedule: (Runnable, Long) -> Unit,
    private val unschedule: (Runnable) -> Unit,
    private val reportFailure: () -> Unit,
) {
    companion object {
        const val TIMEOUT_MS = 1000L
        const val POLL_MS = 25L
        const val MAX_PENDING = 50
    }
    private data class Pending(val task: Runnable, val settled: () -> Unit)
    private val pending = mutableMapOf<String, Pending>()
    val pendingCount: Int get() = synchronized(HermesPreviewPolicy.lock) { pending.size }
    fun cancel(key: String) = synchronized(HermesPreviewPolicy.lock) {
        pending.remove(key)?.let { unschedule(it.task); it.settled() }
    }
    fun clear() = synchronized(HermesPreviewPolicy.lock) {
        val removed = pending.values.toList()
        pending.clear()
        removed.forEach { unschedule(it.task); it.settled() }
    }
    fun await(key: String, valid: () -> Boolean, present: () -> Boolean,
        deliver: () -> Unit, settled: () -> Unit = {}): () -> Unit {
        synchronized(HermesPreviewPolicy.lock) {
            val admitted = try { valid() } catch (error: RuntimeException) {
                reportFailure(); settled(); return {}
            }
            if (!admitted) { settled(); return {} }
            cancel(key)
            if (pending.size >= MAX_PENDING) { settled(); return {} }
            val deadline = clock() + TIMEOUT_MS
            val task = object : Runnable {
                override fun run() {
                    synchronized(HermesPreviewPolicy.lock) {
                        if (pending[key]?.task !== this) return
                        try {
                            if (!valid() || clock() >= deadline) {
                                cancel(key)
                                return
                            }
                            if (present()) {
                                pending.remove(key)
                                try { deliver() } finally { settled() }
                            } else schedule(this, POLL_MS)
                        } catch (error: RuntimeException) {
                            // The new asynchronous boundary owns cleanup; never let
                            // a notification binder failure escape the main looper.
                            if (pending[key]?.task === this) cancel(key)
                            reportFailure()
                        }
                    }
                }
            }
            pending[key] = Pending(task, settled)
            task.run()
            return {
                synchronized(HermesPreviewPolicy.lock) {
                    if (pending[key]?.task === task) cancel(key)
                }
            }
        }
    }
}

/**
 * Android sheds notification updates above a per-package enqueue rate and
 * notify() reports nothing, so bursts are coalesced before they reach it: at
 * most one release per conversation per [WINDOW_MS], spaced [SPACING_MS]
 * across conversations. The latest submission replaces an older pending one
 * and a trailing release always runs after the window; the action re-checks
 * every privacy, dismissal and exact-event guard when it finally runs.
 */
internal class HermesPreviewCoalescer(
    private val clock: () -> Long,
    private val schedule: (Runnable, Long) -> Unit,
    private val unschedule: (Runnable) -> Unit,
    private val reportFailure: () -> Unit,
) {
    companion object {
        const val WINDOW_MS = 1000L
        const val SPACING_MS = 400L
        const val MAX_PENDING = 50
    }
    private val released = mutableMapOf<String, Long>()
    private var lastRelease: Long? = null
    private data class Pending(val task: Runnable, val settled: () -> Unit)
    private val pending = mutableMapOf<String, Pending>()
    val pendingCount: Int get() = synchronized(HermesPreviewPolicy.lock) { pending.size }

    fun cancel(key: String) = synchronized(HermesPreviewPolicy.lock) {
        pending.remove(key)?.let { unschedule(it.task); it.settled() }
    }
    fun clear() = synchronized(HermesPreviewPolicy.lock) {
        val removed = pending.values.toList()
        pending.clear()
        removed.forEach { unschedule(it.task); it.settled() }
    }

    fun submit(key: String, settled: () -> Unit = {}, action: () -> Unit) = synchronized(HermesPreviewPolicy.lock) {
        cancel(key)
        val now = clock()
        released.entries.removeAll { now - it.value >= WINDOW_MS }
        if (dueAt(key) <= now) {
            try { release(key, action, now) } finally { settled() }
            return@synchronized
        }
        // Bounded: the generic alert simply stays when too many conversations wait.
        if (pending.size >= MAX_PENDING) { settled(); return@synchronized }
        val task = object : Runnable {
            override fun run() {
                synchronized(HermesPreviewPolicy.lock) {
                    if (pending[key]?.task !== this) return
                    val current = clock()
                    val due = dueAt(key)
                    if (due > current) {
                        if (!defer(key, this, due - current)) pending.remove(key)?.settled?.invoke()
                        return
                    }
                    pending.remove(key)
                    try { release(key, action, current) } finally { settled() }
                }
            }
        }
        pending[key] = Pending(task, settled)
        if (!defer(key, task, dueAt(key) - now)) pending.remove(key)?.settled?.invoke()
    }

    private fun dueAt(key: String): Long {
        val own = released[key]?.plus(WINDOW_MS) ?: Long.MIN_VALUE
        val any = lastRelease?.plus(SPACING_MS) ?: Long.MIN_VALUE
        return maxOf(own, any)
    }

    private fun defer(key: String, task: Runnable, delay: Long): Boolean = try {
        schedule(task, delay)
        true
    } catch (error: RuntimeException) {
        reportFailure()
        false
    }

    // A release counts against the rate even when its guards then decline to
    // post: that only delays the next update and never over-publishes.
    private fun release(key: String, action: () -> Unit, now: Long) {
        released[key] = now
        lastRelease = now
        try { action() } catch (error: RuntimeException) {
            // Runs on the main looper; a binder failure must not escape it.
            reportFailure()
        }
    }
}
