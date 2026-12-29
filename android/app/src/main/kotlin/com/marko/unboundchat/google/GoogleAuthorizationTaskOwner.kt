// SPDX-License-Identifier: MIT
package com.marko.unboundchat.google

/** Owns an SDK Task slot independently of an Activity or its reply authority. */
internal class GoogleAuthorizationTaskOwner<T> private constructor(private var reply: T?) {
    private var settled = false

    val isSettled: Boolean get() = synchronized(lock) { settled }

    /** Activity disposal removes only the local reply, never the Task slot. */
    fun revokeReply(): T? = synchronized(lock) {
        val owned = reply
        reply = null
        owned
    }

    /** Called only by actual Task completion, or known pre-dispatch refusal. */
    fun complete(): T? = synchronized(lock) {
        if (settled) return@synchronized null
        settled = true
        active.remove(this)
        val owned = reply
        reply = null
        owned
    }

    companion object {
        private val lock = Any()
        private val active = mutableSetOf<GoogleAuthorizationTaskOwner<*>>()
        private const val MAX_OUTSTANDING = 4

        fun <T> acquire(reply: T): GoogleAuthorizationTaskOwner<T>? = synchronized(lock) {
            if (active.size >= MAX_OUTSTANDING) return@synchronized null
            GoogleAuthorizationTaskOwner(reply).also { active.add(it) }
        }
    }
}
