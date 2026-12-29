// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

/** Fixed, content-free diagnostic values shared with the Dart drain. */
internal object HermesPreviewOutcome {
    const val MAX_RECORDS = 20
    val outcomes = setOf("push_register_started", "push_unregister_started", "push_rotate_ok", "push_unregister_ok", "push_receive_ok", "push_failed", "push_register_failed", "push_rotate_failed", "push_receive_failed", "push_unregister_failed", "push_degraded", "shown", "http_204", "http_401", "http_429", "http_503", "http_5xx", "http_other",
        "network_error", "timeout", "malformed_body", "not_scheduled_no_credential",
        "not_scheduled_expired_credential", "not_scheduled_disabled", "schedule_failed",
        "stale_work", "dismissed", "app_foreground", "publication_pending")
    val reasons = setOf("native_json_invalid", "native_crypto_unavailable", "native_permission_refused", "native_state_unavailable", "native_push_unavailable", "recipient_acked", "recipient_missing", "event_missing", "event_expired",
        "event_mismatch", "event_ineligible", "dispatch_missing", "dispatch_expired",
        "channel_missing", "content_silent", "credential_missing", "credential_invalid",
        "credential_expired", "signature_invalid", "keys_unavailable", "device_inactive",
        "generation_changed", "push_revision_changed", "account_inactive", "rate_limited",
        "invalid_request", "method_not_allowed", "operation_unavailable", "internal_error")

    fun reason(value: String?): String = if (value != null && value in reasons) value else "unknown"
}
