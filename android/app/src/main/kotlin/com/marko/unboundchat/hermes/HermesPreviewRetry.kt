// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

/** Bounds retry work to a fresh wake and a small number of transport attempts. */
internal object HermesPreviewRetry {
    const val BACKOFF_SECONDS = 60L
    const val MAX_ATTEMPTS = 3

    fun retryAfterSeconds(value: String?): Long? {
        val seconds = value?.toLongOrNull() ?: return null
        return seconds.takeIf { it >= 0 }?.coerceAtMost(BACKOFF_SECONDS)
    }

    fun shouldRetry(outcome: String?, attempt: Int, receivedAt: Long, now: Long): Boolean =
        outcome in setOf("network_error", "timeout", "http_429", "http_503") &&
            attempt in 0 until MAX_ATTEMPTS - 1 &&
            HermesPreviewPolicy.isFresh(receivedAt, now) &&
            HermesPreviewPolicy.isFresh(receivedAt, now + BACKOFF_SECONDS * 1000 * (attempt + 1))

    fun needsRemint(outcome: String, reason: String): Boolean =
        outcome == "http_401" && reason in setOf(
            "credential_expired", "generation_changed", "push_revision_changed", "signature_invalid")
}
