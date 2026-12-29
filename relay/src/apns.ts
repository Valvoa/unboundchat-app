// SPDX-License-Identifier: MIT
import { validServerAlert, type ServerAlertPayload } from "./server-alerts";
import type { MailboxWake } from "./mailbox/mailbox";
import type { PushDeliveryResult, WakePayload } from "./push";
import type { NotifyClass } from "./notify-classifier";
import { FcmIoAttempt as PushIoAttempt } from "./fcm-io-attempt";

export const APNS_PROVIDER_OWNER = "unboundchat-apns-provider:v1";

export type ApnsEnvironment = "sandbox" | "production";
export interface ApnsTarget {
  token: string;
  environment: ApnsEnvironment;
  topic: string;
}
export interface ApnsSendContext {
  /** Original durable job expiry. Retries cannot renew the recipient's TTL. */
  expiresAt: number;
  requestId: string;
}
export type ApnsSendResult = PushDeliveryResult & { invalidatedAt?: number };
export interface ApnsWakeSender {
  sendMailbox?(target: ApnsTarget, payload: MailboxWake, notify: "answer" | "attention", context: ApnsSendContext): Promise<ApnsSendResult>;
  send(target: ApnsTarget, payload: WakePayload,
    eventClass: Exclude<NotifyClass, "silent">,
    context: ApnsSendContext): Promise<ApnsSendResult>;
}
export interface ApnsIssuerToken {
  token: string;
  issuedAt: number;
  reuseUntil: number;
  configurationHash: string;
}
export interface ApnsClientOptions {
  environment: ApnsEnvironment;
  topic: string;
  configurationHash: string;
  /** Production supplies only the shared, authenticated persisted issuer. */
  issue: () => Promise<ApnsIssuerToken>;
  isCurrent: () => boolean;
  fetcher?: typeof fetch;
  now?: () => number;
  requestTimeoutMs?: number;
}

const MAX_RESPONSE = 4096;
const MAX_PAYLOAD = 4096;
const REQUEST_TIMEOUT = 10_000;
const SERVER_RETRY_FLOOR = 15 * 60 * 1000;
const PROVIDER_TOKEN_RETRY_FLOOR = 20 * 60 * 1000;
const encoder = new TextEncoder();
const endpoint = (environment: ApnsEnvironment) => environment === "sandbox"
  ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com";
const exact = (value: unknown, keys: readonly string[]): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value) &&
  Object.keys(value).length === keys.length && keys.every(key => Object.hasOwn(value, key));

/** Immutable issuer/target and original request/body owners; no local signing. */
export class ApnsClient implements ApnsWakeSender {
  private invalidated = false;
  private readonly controllers = new Set<AbortController>();
  private readonly nativeWork = new Set<Promise<unknown>>();
  private readonly bodyClosers = new Set<() => void>();
  private readonly responseCloses = new WeakMap<Response, Promise<void>>();
  private readonly fetcher: typeof fetch;
  private readonly now: () => number;
  private readonly timeout: number;

  private readonly options: Readonly<ApnsClientOptions>;

  constructor(options: ApnsClientOptions) {
    this.options = Object.freeze({ ...options });
    this.fetcher = options.fetcher ?? ((input, init) => fetch(input, init));
    this.now = options.now ?? Date.now;
    this.timeout = options.requestTimeoutMs ?? REQUEST_TIMEOUT;
    if (!Number.isSafeInteger(this.timeout) || this.timeout < 1 || this.timeout > REQUEST_TIMEOUT)
      throw new Error("invalid_apns_timeout");
  }

  invalidate(): void {
    this.invalidated = true;
    for (const controller of this.controllers) controller.abort();
    for (const close of this.bodyClosers) close();
  }

  /** A rejected/held cleanup remains owned, rather than a clean disposal. */
  async join(): Promise<void> {
    this.invalidate();
    while (this.nativeWork.size > 0) {
      const original = [...this.nativeWork];
      const outcomes = await Promise.allSettled(original);
      // A late original fetch can create its response-body owner before it
      // returns. Join that owner too; a rejection must not end the join early.
      if ([...this.nativeWork].some(work => !original.includes(work))) continue;
      const errors = outcomes.flatMap((outcome, index) =>
        outcome.status === "rejected" && this.nativeWork.has(original[index]!)
          ? [outcome.reason] : []);
      if (errors.length > 0) throw new AggregateError(errors, "apns_native_settlement_unknown");
    }
  }

  private current(): boolean {
    if (this.invalidated) return false;
    try { return this.options.isCurrent(); }
    catch { return false; }
  }

  private own<T>(work: Promise<T>): Promise<T> {
    this.nativeWork.add(work);
    // Attach both observers immediately; actual caller still receives rejection.
    work.then(() => this.nativeWork.delete(work), () => undefined);
    return work;
  }

  async send(target: ApnsTarget, payload: WakePayload,
    eventClass: Exclude<NotifyClass, "silent">,
    context: ApnsSendContext): Promise<ApnsSendResult> {
    return this.sendWake(target, payload, eventClass, context);
  }

  async sendMailbox(target: ApnsTarget, payload: MailboxWake, notify: "answer" | "attention", context: ApnsSendContext): Promise<ApnsSendResult> {
    return this.sendWake(target, payload, notify === "attention" ? "needs_input" : "final", context);
  }

  async sendServerAlert(target: ApnsTarget, payload: ServerAlertPayload, context: ApnsSendContext): Promise<ApnsSendResult> {
    return this.sendWake(target, payload, "needs_input", context);
  }

  private async sendWake(target: ApnsTarget, payload: WakePayload | MailboxWake | ServerAlertPayload, eventClass: Exclude<NotifyClass, "silent">, context: ApnsSendContext): Promise<ApnsSendResult> {
    const originalTarget = Object.freeze({ ...target });
    const originalPayload = Object.freeze({ ...payload });
    const originalContext = Object.freeze({ ...context });
    const attempt = new PushIoAttempt();
    // The actual shared-issuer invocation and pre-dispatch crypto belong to
    // this send too. Close joins them even when no HTTP request exists yet.
    const result = await this.own(this.sendOwned(attempt, originalTarget, originalPayload, eventClass, originalContext)
      .catch((): ApnsSendResult => ({ outcome: this.current() ? "transient" : "configuration" })));
    attempt.finish();
    return { ...result, messageDispatched: attempt.messageDispatched,
      ioSettlement: attempt.settled ? "settled" : "unknown",
      ...(attempt.settled ? {} : { whenSettled: attempt.whenSettled,
        observeSettlement: (observer: () => void) => attempt.onSettled(observer) }) };
  }

  private async sendOwned(attempt: PushIoAttempt, target: ApnsTarget,
    payload: WakePayload | MailboxWake | ServerAlertPayload, eventClass: Exclude<NotifyClass, "silent">,
    context: ApnsSendContext): Promise<ApnsSendResult> {
    if (!this.current() || this.nativeWork.size >= 256 || this.controllers.size >= 256 || target.environment !== this.options.environment ||
      target.topic !== this.options.topic || !validTarget(target) ||
      !validWake(payload) || !Number.isSafeInteger(context.expiresAt) ||
      context.expiresAt <= this.now() || !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(context.requestId) ||
      !["final", "needs_input"].includes(eventClass)) return { outcome: "configuration" };
    const issuer = await this.options.issue();
    if (!this.current() || issuer.configurationHash !== this.options.configurationHash ||
      !Number.isSafeInteger(issuer.issuedAt) || issuer.issuedAt < 0 ||
      !Number.isSafeInteger(issuer.reuseUntil) ||
      issuer.issuedAt > this.now() || issuer.reuseUntil <= this.now() ||
      issuer.reuseUntil - issuer.issuedAt > 40 * 60 * 1000 ||
      typeof issuer.token !== "string" || issuer.token.length > 4096 ||
      !/^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(issuer.token))
      return { outcome: "configuration" };
    const collapse = await crypto.subtle.digest("SHA-256", encoder.encode(JSON.stringify([
      "unbound-apns-wake:v1", ...("event" in payload ? ["server-alert", payload.binding, payload.event, payload.time] : "v" in payload ? [payload.binding, payload.device, payload.epoch] : [payload.gatewayId, payload.channelId]), eventClass,
    ])));
    if (!this.current() || context.expiresAt <= this.now()) return { outcome: "configuration" };
    const collapseId = [...new Uint8Array(collapse)].map(byte => byte.toString(16).padStart(2, "0")).join("");
    const body = JSON.stringify({ aps: { alert: { title: "UnboundChat" }, sound: "default",
      "content-available": 1 }, ...("event" in payload ? { binding: payload.binding, event: payload.event, time: payload.time } : "v" in payload ? { v: payload.v, binding: payload.binding, device: payload.device, epoch: payload.epoch, cursor: payload.cursor } : { event_type: payload.eventType, gateway_id: payload.gatewayId,
      channel_id: payload.channelId, event_id: payload.eventId, cursor: String(payload.cursor) }) });
    if (encoder.encode(body).byteLength > MAX_PAYLOAD) return { outcome: "configuration" };
    const controller = new AbortController();
    this.controllers.add(controller);
    attempt.onSettled(() => this.controllers.delete(controller));
    const deadline = Math.min(this.now() + this.timeout, context.expiresAt, issuer.reuseUntil);
    let late = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      if (!this.current() || deadline <= this.now()) return { outcome: "configuration" };
      const ticket = attempt.begin(true);
      // Capture synchronous adapter failure as well as the returned original
      // fetch. A thrown adapter cannot prove that no physical effect occurred.
      const dispatched = new Promise<Response>(resolve => resolve(this.fetcher(`${endpoint(target.environment)}/3/device/${target.token}`,
        { method: "POST", redirect: "error", signal: controller.signal,
          headers: { authorization: `bearer ${issuer.token}`, "content-type": "application/json",
            "apns-topic": target.topic, "apns-push-type": "alert", "apns-priority": "10",
            "apns-expiration": String(Math.floor(context.expiresAt / 1000)),
            "apns-collapse-id": collapseId, "apns-id": context.requestId }, body })));
      const pending = this.own(dispatched.then(response => {
          attempt.received(ticket, response, true);
          if (late || !this.current()) this.cancel(response, attempt);
          return response;
        }, error => { attempt.fetchRejected(ticket); throw error; }));
      const response = await Promise.race([pending, new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => { late = true; controller.abort(); reject(new Error("apns_request_timeout")); }, Math.max(1, deadline - this.now()));
      })]);
      if (!this.current()) { this.cancel(response, attempt); return { outcome: "configuration" }; }
      const bytes = await this.read(response, attempt, controller, deadline);
      if (!this.current()) return { outcome: "configuration" };
      if (response.status === 200) return bytes.byteLength === 0 ? { outcome: "success" } : { outcome: "configuration" };
      // The documented server-error floor applies even when a provider's
      // bounded, fully settled error body is empty or not valid JSON.
      if (response.status >= 500 && response.status <= 599)
        return { outcome: "transient", scope: "provider", providerNotBefore: this.now() + SERVER_RETRY_FLOOR };
      let error: unknown;
      try { error = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes)); }
      catch { return { outcome: "configuration" }; }
      if (!exact(error, response.status === 410 ? ["reason", "timestamp"] : ["reason"]) ||
        typeof error.reason !== "string") return { outcome: "configuration" };
      if (response.status === 410 && error.reason === "Unregistered" &&
        typeof error.timestamp === "number" && Number.isSafeInteger(error.timestamp) &&
        error.timestamp >= 0 && error.timestamp <= this.now())
        return { outcome: "permanent_invalid_target", invalidatedAt: error.timestamp };
      if (response.status === 429 && error.reason === "TooManyProviderTokenUpdates")
        return { outcome: "transient", scope: "provider", providerNotBefore: this.now() + PROVIDER_TOKEN_RETRY_FLOOR };
      if (response.status === 429 && error.reason === "TooManyRequests") return { outcome: "transient", scope: "job" };
      return { outcome: "configuration" };
    } finally {
      clearTimeout(timer);
      // A returned request/response is still represented by original attempt
      // settlement, even after this foreground timeout returns UNKNOWN.
      if (!late) this.controllers.delete(controller);
    }
  }

  private cancel(response: Response, attempt: PushIoAttempt): void {
    if (response.body === null) { attempt.responseSettled(response); return; }
    if (this.responseCloses.has(response)) return;
    const close = this.own(response.body.cancel().then(() => attempt.responseSettled(response)));
    this.responseCloses.set(response, close);
    close.catch(() => undefined); // Original close retained in nativeWork; join rejects.
  }

  private async read(response: Response, attempt: PushIoAttempt, controller: AbortController, deadline: number): Promise<Uint8Array> {
    if (response.body === null) { attempt.responseSettled(response); return new Uint8Array(); }
    const reader = response.body.getReader();
    const chunks: Uint8Array[] = [];
    let total = 0;
    let cancelling = false;
    let closing: Promise<void> | null = null;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const reading = this.own((async () => {
      while (true) {
        const value = await reader.read();
        // reader.cancel can resolve a pending read BEFORE raw asynchronous
        // onCancel finishes. Only the original close may retire that debt.
        if (value.done) { if (!cancelling) attempt.responseSettled(response); break; }
        total += value.value.byteLength;
        if (total > MAX_RESPONSE || !this.current()) throw new Error("apns_response_refused");
        chunks.push(value.value);
      }
      const bytes = new Uint8Array(total);
      let offset = 0;
      for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.length; }
      return bytes;
    })());
    const cancel = () => {
      if (closing !== null) return;
      cancelling = true;
      closing = this.own(reader.cancel().then(() => {
        attempt.responseSettled(response);
        this.nativeWork.delete(reading);
        this.bodyClosers.delete(cancel);
      }));
      this.responseCloses.set(response, closing);
      closing.catch(() => undefined); // Exact held/rejected cancel stays in nativeWork.
    };
    this.bodyClosers.add(cancel);
    controller.signal.addEventListener("abort", cancel, { once: true });
    if (controller.signal.aborted) cancel();
    try {
      const bytes = await Promise.race([reading, new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => { controller.abort(); cancel(); reject(new Error("apns_body_timeout")); }, Math.max(1, deadline - this.now()));
      })]);
      if (cancelling || controller.signal.aborted || deadline <= this.now()) {
        throw new Error("apns_body_departed");
      }
      return bytes;
    } catch (error) { cancel(); throw error; }
    finally {
      clearTimeout(timer);
      controller.signal.removeEventListener("abort", cancel);
      if (!cancelling) {
        this.bodyClosers.delete(cancel);
        reader.releaseLock();
      }
    }
  }
}

function validTarget(target: ApnsTarget): boolean {
  return typeof target.token === "string" && target.token.length >= 16 && target.token.length <= 4096 &&
    target.token.length % 2 === 0 && /^[0-9a-f]+$/i.test(target.token) &&
    typeof target.topic === "string" && /^[A-Za-z0-9][A-Za-z0-9.-]{0,254}$/.test(target.topic) &&
    ["sandbox", "production"].includes(target.environment);
}
function validWake(payload: WakePayload | MailboxWake | ServerAlertPayload): boolean {
  if ("event" in payload) return validServerAlert(payload);
  if ("v" in payload) return payload.v === 1 && /^gw-[A-Za-z0-9_-]{1,80}$/.test(payload.binding) && /^[0-9a-f]{32}$/.test(payload.device) && Number.isSafeInteger(payload.epoch) && payload.epoch > 0 && Number.isSafeInteger(payload.cursor) && payload.cursor > 0;
  return payload.eventType === "unbound_relay_event" &&
    [payload.gatewayId, payload.channelId, payload.eventId].every(value => typeof value === "string" &&
      value.length > 0 && value.length <= 200 && !/[\u0000-\u001f\u007f]/.test(value)) &&
    Number.isSafeInteger(payload.cursor) && payload.cursor > 0;
}
