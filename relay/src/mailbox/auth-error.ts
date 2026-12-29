// SPDX-License-Identifier: MIT
import { MailboxError } from "./wire";

type MailboxAuthReason = "registry_unavailable" | "device_not_member" | "provisioning_expired" |
  "provisional_connector_required" | "binding_mismatch" | "provider_invalid" | "challenge_expired" |
  "challenge_mismatch" | "challenge_replayed" | "signature_invalid" | "membership_changed" |
  "account_rejected" | "origin_mismatch";

/** Keep the established wire error code; add a fixed, content-free check name. */
export class MailboxAuthError extends MailboxError {
  constructor(readonly reason: MailboxAuthReason, code = "unauthenticated", status = 401) { super(code, status); }
}

export function authRequire(value: unknown, reason: MailboxAuthReason, code = "unauthenticated", status = 401): asserts value {
  if (!value) throw new MailboxAuthError(reason, code, status);
}

/** Native messages and hostile frame fields must never become log fields. */
export function authRejectionReason(error: unknown): string {
  if (error instanceof MailboxAuthError) return error.reason;
  if (error instanceof MailboxError) {
    switch (error.code) {
      case "invalid_shape": case "invalid_encoding": case "invalid_envelope":
      case "quota_exceeded": case "temporarily_unavailable": case "forbidden":
      case "stale_epoch": case "downgrade_refused": case "limit_exceeded":
      case "unauthenticated": case "account_proof_required": return error.code;
    }
  }
  return "mailbox_auth_rejected";
}
