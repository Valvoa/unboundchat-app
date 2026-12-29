// SPDX-License-Identifier: MIT
package com.marko.unboundchat

/**
 * The one process-owned engine that the embedding finds by [id].
 *
 * Pure (no Flutter or Android types) so JVM tests can prove publication order
 * and every withdrawal without JNI.
 */
internal class StreamingEngineSlot<H : Any, E : Any>(
    val id: String,
    private val cache: Cache<E>,
    private val engineOf: (H) -> E,
) {
    interface Cache<E : Any> {
        fun get(id: String): E?
        fun put(id: String, engine: E)
        fun remove(id: String)
    }

    var holder: H? = null
        private set

    /**
     * Publishes the live holder's engine (creating a fresh one if none is live)
     * and only then runs [hostCreate] with it. FlutterFragmentActivity creates or
     * restores its FlutterFragment inside super.onCreate, and a cached-engine
     * fragment looks its engine up by id right there; a missing entry throws.
     */
    fun beforeHostCreate(create: () -> H, hostCreate: (H) -> Unit): H {
        val live = holder ?: create().also {
            holder = it
            cache.put(id, engineOf(it))
        }
        hostCreate(live)
        return live
    }

    /**
     * Retirement or engine death. The next host gets a fresh engine; a retired
     * one is never revived. A stale holder cannot withdraw its successor.
     */
    fun withdraw(retired: H) {
        if (holder === retired) holder = null
        if (cache.get(id) === engineOf(retired)) cache.remove(id)
    }
}
