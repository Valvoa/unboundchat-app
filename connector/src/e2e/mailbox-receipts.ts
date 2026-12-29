// SPDX-License-Identifier: MIT
/** The wire is untrusted: only reviewed protocol tokens enter operational logs. */
const frameCodes: Record<string, string> = {
  stored: "mailbox_receipt_frame_stored",
  blob_reserved: "mailbox_receipt_frame_blob_reserved",
  error: "mailbox_receipt_frame_error",
  batch: "mailbox_receipt_frame_batch",
  list_batch: "mailbox_receipt_frame_list_batch",
  registered: "mailbox_receipt_frame_registered",
  pair: "mailbox_receipt_frame_pair",
  recovery: "mailbox_receipt_frame_recovery",
  recovery_exchange: "mailbox_receipt_frame_recovery_exchange",
  authenticated: "mailbox_receipt_frame_authenticated",
  challenge: "mailbox_receipt_frame_challenge",
  live_opened: "mailbox_receipt_frame_live_opened",
  live_sent: "mailbox_receipt_frame_live_sent",
  live_packet: "mailbox_receipt_frame_live_packet",
  push_target_ok: "mailbox_receipt_frame_push_target_ok",
  server_alerts_configured: "mailbox_receipt_frame_server_alerts_configured",
  publish_refused: "mailbox_receipt_frame_publish_refused",
};
const relayCodes: Record<string, string> = {
  idempotency_conflict: "mailbox_relay_idempotency_conflict",
  sequence_gap: "mailbox_relay_sequence_gap",
  quota_exceeded: "mailbox_relay_quota_exceeded",
  cloud_storage_quota_exceeded: "mailbox_relay_cloud_storage_quota_exceeded",
  cloud_history_capacity_exceeded: "mailbox_relay_cloud_history_capacity_exceeded",
  cloud_device_quota_exceeded: "mailbox_relay_cloud_device_quota_exceeded",
  cloud_binding_quota_exceeded: "mailbox_relay_cloud_binding_quota_exceeded",
  cloud_paid_required: "mailbox_relay_cloud_paid_required",
  cloud_authority_unavailable: "mailbox_relay_cloud_authority_unavailable",
  cloud_identity_conflict: "mailbox_relay_cloud_identity_conflict",
  temporarily_unavailable: "mailbox_relay_temporarily_unavailable",
  storage_overflow: "mailbox_relay_storage_overflow",
  invalid_encoding: "mailbox_relay_invalid_encoding",
  invalid_shape: "mailbox_relay_invalid_shape",
  invalid_envelope: "mailbox_relay_invalid_envelope",
  limit_exceeded: "mailbox_relay_limit_exceeded",
  stale_epoch: "mailbox_relay_stale_epoch",
  unauthenticated: "mailbox_relay_unauthenticated",
  forbidden: "mailbox_relay_forbidden",
  recipient_mismatch: "mailbox_relay_recipient_mismatch",
  replay_rejected: "mailbox_relay_replay_rejected",
  unknown_operation: "mailbox_relay_unknown_operation",
};
export function receiptFrameLog(frame: unknown, log: (code: string) => void): void {
  const value = frame as { type?: unknown; code?: unknown } | null;
  log(typeof value?.type === "string" && Object.hasOwn(frameCodes, value.type) ? frameCodes[value.type]! : "mailbox_receipt_frame_other");
  if (value?.type === "error") log(relayLogCode(value.code));
}
function relayLogCode(code: unknown): string {
  return typeof code === "string" && Object.hasOwn(relayCodes, code) ? relayCodes[code]! : "mailbox_relay_other";
}
/** A consumed rejection leaves the socket synchronized, unlike an unknown receipt. */
export class MailboxRejection extends Error {
  readonly code: string;
  constructor(code: string) {
    super("mailbox_relay_rejected");
    this.code = Object.hasOwn(relayCodes, code) ? code : "other";
  }
  static read(frame: any): MailboxRejection | undefined {
    if (!frame || Array.isArray(frame) || frame.type !== "error" || Object.keys(frame).sort().join() !== "code,type" || typeof frame.code !== "string") return;
    return new MailboxRejection(frame.code);
  }
}
/** mailbox_publish_refusal_v1 names the refused submission. Anything but the
 * exact canonical shape is no refusal; the caller matches id and hash. */
export function readPublishRefusal(frame: any): { id: string; hash: string } | undefined {
  if (!frame || Array.isArray(frame) || frame.type !== "publish_refused" || Object.keys(frame).sort().join() !== "code,hash,id,type") return;
  if (frame.code !== "idempotency_conflict" || typeof frame.id !== "string" || !/^[0-9a-f]{32}$/.test(frame.id) || typeof frame.hash !== "string" || !/^[0-9a-f]{64}$/.test(frame.hash)) return;
  return { id: frame.id, hash: frame.hash };
}
