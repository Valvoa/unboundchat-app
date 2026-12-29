// SPDX-License-Identifier: MIT
import { FcmIoAttempt } from "./fcm-io-attempt";
import type { PushDeliveryResult, WakePayload } from "./push";
import { encryptWake, vapidAuthorization } from "./webpush-crypto";
import { parseWebPushTarget, publicPushAddress, resolvePushAddresses, type PushAddressResolver } from "./webpush-endpoint";
import { sendPinnedWebPush, type WebPushTransport } from "./webpush-transport";
import { validServerAlert, type ServerAlertPayload } from "./server-alerts";
import type { MailboxWake } from "./mailbox/mailbox";

export interface WebPushEnvironment { WEBPUSH_VAPID_JWK?: string; WEBPUSH_VAPID_SUBJECT?: string }
export interface WebPushWakeSender { send(target: string, payload: WakePayload): Promise<PushDeliveryResult> }
function log(outcome: string, errorCode?: string, error?: unknown): void {
  console.log(JSON.stringify({ event: `push.webpush.${outcome}`, ...(errorCode ? {
    errorCode, errorType: error instanceof Error ? error.name : "WebPushUnavailable",
  } : {}) }));
}
export class WebPushClient implements WebPushWakeSender {
  constructor(private readonly options: { environment: WebPushEnvironment; isCurrent: () => boolean;
    resolver?: PushAddressResolver; transport?: WebPushTransport; timeoutMs?: number; now?: () => number }) {}
  async send(credential: string, payload: WakePayload): Promise<PushDeliveryResult> {
    return this.deliver(credential, payload);
  }
  async sendServerAlert(credential: string, payload: ServerAlertPayload): Promise<PushDeliveryResult> {
    return this.deliver(credential, payload);
  }
  async sendMailbox(credential: string, payload: MailboxWake): Promise<PushDeliveryResult> {
    return this.deliver(credential, payload);
  }
  private async deliver(credential: string, payload: WakePayload | ServerAlertPayload | MailboxWake): Promise<PushDeliveryResult> {
    const io = new FcmIoAttempt();
    const abort = new AbortController();
    let timer: ReturnType<typeof setTimeout> | undefined;
    log("started");
    try {
      const result = await Promise.race([this.sendOwned(io, abort.signal, credential, payload),
        new Promise<PushDeliveryResult>(resolve => {
          timer = setTimeout(() => { abort.abort(); log("timedOut", "webpush_timed_out"); resolve({ outcome: "transient" }); }, this.options.timeoutMs ?? 10_000);
        })]);
      io.finish();
      return { ...result, messageDispatched: io.messageDispatched, ioSettlement: io.settled ? "settled" : "unknown",
        whenSettled: io.whenSettled, observeSettlement: observer => io.onSettled(observer) };
    } catch (error) {
      io.finish();
      log("failed", "webpush_send_failed", error);
      return { outcome: "transient", messageDispatched: io.messageDispatched, ioSettlement: io.settled ? "settled" : "unknown",
        whenSettled: io.whenSettled, observeSettlement: observer => io.onSettled(observer) };
    } finally { clearTimeout(timer); }
  }
  private async sendOwned(io: FcmIoAttempt, signal: AbortSignal, credential: string, payload: WakePayload | ServerAlertPayload | MailboxWake): Promise<PushDeliveryResult> {
    let target;
    try { target = parseWebPushTarget(credential); } catch (error) {
      log("failed", "webpush_target_invalid", error); return { outcome: "permanent_invalid_target" };
    }
    const source = this.options.environment.WEBPUSH_VAPID_JWK;
    const subject = this.options.environment.WEBPUSH_VAPID_SUBJECT;
    if (!source || !subject || source.length > 4096) { log("degraded", "webpush_configuration_missing"); return { outcome: "configuration" }; }
    const url = new URL(target.endpoint);
    let authorization: string;
    try { authorization = await vapidAuthorization(JSON.parse(source), subject, url.origin, this.options.now?.() ?? Date.now()); }
    catch (error) { log("failed", "webpush_configuration_invalid", error); return { outcome: "configuration" }; }
    const addresses = await (this.options.resolver ?? resolvePushAddresses)(url.hostname.replace(/^\[|\]$/g, ""));
    if (!addresses.length || addresses.some(ip => !publicPushAddress(ip))) { log("failed", "webpush_private_address"); return { outcome: "permanent_invalid_target" }; }
    // Construct the exact content-free wake; extra caller fields never leave.
    let wire: object;
    if ("event" in payload && validServerAlert(payload)) {
      wire = { binding: payload.binding, event: payload.event, time: String(payload.time) };
    } else if ("v" in payload && payload.v === 1 && /^gw-[A-Za-z0-9_-]{1,80}$/.test(payload.binding) &&
      /^[0-9a-f]{32}$/.test(payload.device) && Number.isSafeInteger(payload.epoch) && payload.epoch > 0 && Number.isSafeInteger(payload.cursor) && payload.cursor > 0 &&
      Object.keys(payload).sort().join(",") === "binding,cursor,device,epoch,v") {
      wire = { v: "1", binding: payload.binding, device: payload.device, epoch: String(payload.epoch), cursor: String(payload.cursor) };
    } else if ("eventType" in payload && payload.eventType === "unbound_relay_event" && [payload.gatewayId, payload.channelId, payload.eventId].every(id => typeof id === "string" && id.length > 0 && id.length <= 200) &&
      Number.isSafeInteger(payload.cursor) && payload.cursor >= 0) {
      wire = { event_type: payload.eventType, gateway_id: payload.gatewayId, channel_id: payload.channelId, event_id: payload.eventId, cursor: String(payload.cursor) };
    } else { log("failed", "webpush_payload_invalid"); return { outcome: "configuration" }; }
    const body = await encryptWake(new TextEncoder().encode(JSON.stringify(wire)), target.p256dh, target.auth);
    if (signal.aborted || !this.options.isCurrent()) return { outcome: "configuration" };
    const ticket = io.begin(true);
    let closed = false;
    // A socket is physically settled only after its close, including on timeout.
    const onClosed = () => { closed = true; io.fetchRejected(ticket); };
    const response = await (this.options.transport ?? sendPinnedWebPush)(url, addresses[0]!, {
      "Content-Type": "application/octet-stream", "Content-Encoding": "aes128gcm", TTL: "300", Urgency: "normal", Authorization: authorization,
    }, body, signal, onClosed);
    const evidence = new Response(null);
    io.received(ticket, evidence, true);
    if (closed) io.responseSettled(evidence);
    const status = response.status;
    if (status >= 200 && status < 300) { log("ok"); return { outcome: "success" }; }
    if (status === 404 || status === 410) { log("degraded", "webpush_target_gone"); return { outcome: "permanent_invalid_target" }; }
    if (status === 429) { log("degraded", "webpush_rate_limited"); return { outcome: "transient", scope: "provider", floor: "quota",
      providerNotBefore: (this.options.now?.() ?? Date.now()) + Math.min(3600, Math.max(60, Number(response.retryAfter) || 60)) * 1000 }; }
    if (status === 401 || status === 403) { log("failed", "webpush_auth_refused"); return { outcome: "configuration" }; }
    if (status >= 300 && status < 400) { log("failed", "webpush_redirect_refused"); return { outcome: "permanent_invalid_target" }; }
    log("degraded", "webpush_provider_unavailable");
    return { outcome: "transient" };
  }
}
