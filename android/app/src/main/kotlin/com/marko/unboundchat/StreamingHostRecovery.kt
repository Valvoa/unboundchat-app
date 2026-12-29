// SPDX-License-Identifier: MIT
package com.marko.unboundchat

/** The embedding ignores lifecycle events after another host evicts its fragment. */
internal class StreamingHostRecovery {
    private var attached = false
    private var evicted = false
    private var recreationRequested = false

    fun onAttached() {
        attached = true
        evicted = false
    }

    fun onDetached() {
        if (attached) evicted = true
        attached = false
    }

    /** Only a foreground return may reclaim the engine; detach itself must not. */
    fun onResume(canRecreate: Boolean, recreate: () -> Unit): Boolean {
        if (!evicted || recreationRequested || !canRecreate) return false
        recreationRequested = true
        recreate()
        return true
    }
}
