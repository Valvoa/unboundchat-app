// SPDX-License-Identifier: MIT
package com.marko.unboundchat

/** Pure ownership rules, independent of the embedding and Android runtime. */
internal class StreamingEngineBinding<A : Any>(
    private val attachChannels: (A) -> Unit = {},
    private val detachChannels: (A) -> Unit = {},
) {
    var revision = 0L
        private set
    var activity: A? = null
        private set
    var hasOwner = false
        private set
    /** Native work (an export picker) that must outlive the host that started it. */
    var nativeWork = false
        private set
    var disposed = false
        private set

    fun attach(host: A) {
        check(!disposed)
        if (activity === host) return
        // The embedding may move an exclusive engine to a new Activity before
        // the old host's cleanup arrives (for example, a notification launch).
        activity?.let { detachChannels(it) }
        revision++
        activity = host
        attachChannels(host)
    }

    fun detach(host: A): Boolean {
        if (activity !== host) return false
        detachChannels(host)
        activity = null
        revision++
        return true
    }

    fun setOwner(active: Boolean) {
        check(!disposed)
        if (hasOwner != active) revision++
        hasOwner = active
    }

    fun setNativeWork(active: Boolean) {
        // Engine teardown settles native work after dispose; nothing to own then.
        if (disposed || nativeWork == active) return
        nativeWork = active
        revision++
    }

    fun shouldRetire(): Boolean = !disposed && activity == null && !hasOwner && !nativeWork

    fun canRetire(expectedRevision: Long): Boolean =
        shouldRetire() && revision == expectedRevision

    fun dispose() {
        check(activity == null)
        disposed = true
        hasOwner = false
        nativeWork = false
    }
}
