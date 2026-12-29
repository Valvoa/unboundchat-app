// SPDX-License-Identifier: MIT
import { validServerAlert, type ServerAlertPayload } from "./server-alerts";
import type { MailboxWake } from "./mailbox/mailbox";
import { FcmIoAttempt } from "./fcm-io-attempt";
import type { NotifyClass } from "./notify-classifier";
import type { PushDeliveryResult, WakePayload } from "./push";

const OAUTH_SCOPE = "https://www.googleapis.com/auth/firebase.messaging";
const OAUTH_ENDPOINT = "https://oauth2.googleapis.com/token";
const FCM_ENDPOINT_PREFIX = "https://fcm.googleapis.com/v1/projects/";
const MAX_CREDENTIAL_BYTES = 65_536;
const MAX_PRIVATE_KEY_BYTES = 32_768;
const MAX_RESPONSE_BYTES = 16_384;
const REQUEST_TIMEOUT_MS = 10_000;
const TOKEN_REFRESH_SKEW_MS = 60_000;
const MAX_RELAY_ID_CHARACTERS = 200;
const PUBLIC_ANDROID_PACKAGE = "com.marko.unboundchat";
const STAGING_ANDROID_PACKAGE = "com.marko.unboundchat.staging";

type FcmAndroidPackage =
  | typeof PUBLIC_ANDROID_PACKAGE
  | typeof STAGING_ANDROID_PACKAGE;

export type FcmSendResult = PushDeliveryResult;

export interface FcmWakeSender {
  send(fid: string, payload: WakePayload, eventClass?: Exclude<NotifyClass, "silent">): Promise<FcmSendResult>;
}

interface ServiceAccount {
  projectId: string;
  clientEmail: string;
  privateKey: string;
  tokenUri: string;
}

interface FcmClientOptions {
  serviceAccountJson: string;
  credentialRevision: unknown;
  /** Trusted snapshot/admission guard; never supplied by a remote caller. */
  isCurrent?: () => boolean;
  androidPackageName?: unknown;
  fetcher?: typeof fetch;
  now?: () => number;
  requestTimeoutMs?: number;
  /** Fixture cancellation clock; production uses the native timer unchanged. */
  cancellationTimer?: FcmCancellationTimer;
}

type FcmCancellationTimer = (callback: () => void, timeoutMs: number) => () => void;

function defaultCancellationTimer(callback: () => void, timeoutMs: number): () => void {
  const timer = setTimeout(callback, timeoutMs);
  return () => clearTimeout(timer);
}

export class FcmClient implements FcmWakeSender {
  private source: string;
  private readonly credentialRevision: number | null;
  private readonly isCurrent: () => boolean;
  private invalidated = false;
  private readonly fetcher: typeof fetch;
  private readonly now: () => number;
  private readonly requestTimeoutMs: number;
  private readonly cancellationTimer: FcmCancellationTimer;
  private readonly androidPackageName: FcmAndroidPackage | null;
  private credentials: ServiceAccount | null | undefined;
  private accessToken: { value: string; expiresAt: number } | null = null;

  constructor(options: FcmClientOptions) {
    this.source = options.serviceAccountJson;
    this.credentialRevision = parseFcmCredentialRevision(
      options.credentialRevision,
    );
    this.isCurrent = options.isCurrent ?? (() => true);
    this.fetcher = options.fetcher ?? ((input, init) => fetch(input, init));
    this.now = options.now ?? Date.now;
    this.requestTimeoutMs = options.requestTimeoutMs ?? REQUEST_TIMEOUT_MS;
    this.cancellationTimer = options.cancellationTimer ?? defaultCancellationTimer;
    this.androidPackageName = parseAndroidPackageName(
      options.androidPackageName,
    );
  }

  /** Permanently supersedes this instance, including all of its in-flight work. */
  invalidate(): void {
    this.invalidated = true;
    this.source = "";
    this.credentials = null;
    this.accessToken = null;
  }

  private current(): boolean {
    if (this.invalidated || this.credentialRevision === null) return false;
    try {
      if (this.isCurrent()) return true;
    } catch (error) {
      void error;
    }
    // A pause may later resume the same snapshot, but may not reuse this cache.
    // Snapshot supersession additionally calls invalidate() through the owner.
    this.credentials = undefined;
    this.accessToken = null;
    return false;
  }

  async send(fid: string, payload: WakePayload, eventClass: Exclude<NotifyClass, "silent"> = "final"): Promise<FcmSendResult> {
    return this.sendWake(fid, payload, eventClass);
  }

  async sendMailbox(fid: string, payload: MailboxWake, notify: "answer" | "attention"): Promise<FcmSendResult> {
    return this.sendWake(fid, payload, notify === "attention" ? "needs_input" : "final");
  }

  async sendServerAlert(fid: string, payload: ServerAlertPayload): Promise<FcmSendResult> {
    return this.sendWake(fid, payload, "needs_input");
  }

  private async sendWake(fid: string, payload: WakePayload | MailboxWake | ServerAlertPayload, eventClass: Exclude<NotifyClass, "silent">): Promise<FcmSendResult> {
    const attempt = new FcmIoAttempt();
    const operationId = crypto.randomUUID();
    const startedAt = this.now();
    console.log(JSON.stringify({ event: "push.fcm.started", operationId }));
    let result: FcmSendResult;
    try { result = await this.sendOwned(attempt, fid, payload, eventClass, operationId); }
    catch (error) { void error; result = { outcome: "transient" }; }
    attempt.finish();
    // This boundary reports lower-layer outcomes without provider bodies or credentials.
    const errorCode = result.outcome === "configuration" ? "fcm_configuration_refused"
      : result.outcome === "permanent_invalid_target" ? "fcm_target_invalid"
      : result.outcome === "transient" ? "fcm_delivery_unavailable" : undefined;
    console.log(JSON.stringify({
      event: result.outcome === "success" ? "push.fcm.ok" : "push.fcm.degraded",
      operationId, outcome: result.outcome, elapsedMs: Math.max(0, this.now() - startedAt),
      messageDispatched: attempt.messageDispatched,
      ioSettlement: attempt.settled ? "settled" : "unknown",
      ...(errorCode ? { errorCode, errorType: "FcmDeliveryError" } : {}),
    }));
    return { ...result, messageDispatched: attempt.messageDispatched,
      ioSettlement: attempt.settled ? "settled" : "unknown",
      ...(attempt.settled ? {} : { whenSettled: attempt.whenSettled, observeSettlement: (observer: () => void) => attempt.onSettled(observer) }) };
  }

  private async sendOwned(attempt: FcmIoAttempt, fid: string, payload: WakePayload | MailboxWake | ServerAlertPayload, eventClass: Exclude<NotifyClass, "silent">, operationId: string, reauthorize = true): Promise<FcmSendResult> {
    if (!this.current()) return { outcome: "configuration" };
    if (this.androidPackageName === null) return { outcome: "configuration" };
    if (!validFid(fid)) return { outcome: "permanent_invalid_target" };
    if (!validWake(payload)) return { outcome: "configuration" };
    const credentials = this.getCredentials();
    if (credentials === null) return { outcome: "configuration" };
    const token = await this.getAccessToken(credentials, attempt);
    if (typeof token !== "string") return token;
    if (!this.current()) return { outcome: "configuration" };
    const collapseKey = await wakeCollapseKey(payload, eventClass);
    if (!this.current()) return { outcome: "configuration" };
    const body = JSON.stringify({
      message: {
        fid,
        data: "event" in payload ? { binding: payload.binding, event: payload.event, time: String(payload.time) } : "v" in payload ? { v: "1", binding: payload.binding, device: payload.device, epoch: String(payload.epoch), cursor: String(payload.cursor) } : {
          event_type: payload.eventType, gateway_id: payload.gatewayId,
          channel_id: payload.channelId, event_id: payload.eventId, cursor: String(payload.cursor),
        },
        android: {
          // Only the two ID-only wake schemas may reach a locked device.
          ...("v" in payload || "eventType" in payload ? { direct_boot_ok: true } : {}),
          priority: "HIGH",
          ttl: "event" in payload ? "86400s" : "v" in payload ? "86400s" : "2419200s",
          collapse_key: collapseKey,
          restricted_package_name: this.androidPackageName,
        },
      },
    });
    let response: Response;
    try {
      response = await this.boundedFetch(
        attempt, true,
        `${FCM_ENDPOINT_PREFIX}${
          encodeURIComponent(credentials.projectId)
        }/messages:send`,
        {
          method: "POST",
          headers: {
            authorization: `Bearer ${token}`,
            "content-type": "application/json",
          },
          body,
        },
      );
    } catch (error) {
      return {
        outcome: error instanceof StaleFcmCredentialError
          ? "configuration"
          : "transient",
      };
    }
    if (!this.current()) {
      void cancelResponse(response, this.requestTimeoutMs, () => attempt.responseSettled(response), this.cancellationTimer);
      return { outcome: "transient" };
    }
    if (response.status === 401) {
      // A late refusal must not evict a token acquired by another send.
      const evicted = this.accessToken?.value === token;
      if (evicted) this.accessToken = null;
      console.log(JSON.stringify({
        event: "push.fcmAuth.degraded", operationId, status: 401,
        errorType: "AuthenticationError", errorCode: "fcm_auth_refused",
        reauthorize, evicted,
      }));
      try {
        await discardBounded(
          response, MAX_RESPONSE_BYTES, this.requestTimeoutMs,
          () => attempt.responseSettled(response), this.cancellationTimer,
        );
      } catch (error) {
        void error;
        return { outcome: "transient" };
      }
      if (!this.current()) return { outcome: "transient" };
      // Only a confirmed refusal with settled I/O permits one resend. Preserve
      // the same credential fence and target; no timeout can authorize a retry.
      return reauthorize && attempt.settled
        ? this.sendOwned(attempt, fid, payload, eventClass, operationId, false)
        : { outcome: "configuration" };
    }
    const knownTransient = fcmTransient(response, this.now());
    if (knownTransient !== null) {
      try {
        await discardBounded(
          response,
          MAX_RESPONSE_BYTES,
          this.requestTimeoutMs,
          () => attempt.responseSettled(response),
          this.cancellationTimer,
        );
      } catch (error) {
        void error;
      }
      return this.current() ? knownTransient : { outcome: "transient" };
    }
    try {
      if (response.ok) {
        await discardBounded(
          response,
          MAX_RESPONSE_BYTES,
          this.requestTimeoutMs,
          () => attempt.responseSettled(response),
          this.cancellationTimer,
        );
        return { outcome: this.current() ? "success" : "transient" };
      }
      const error = await readBoundedJson(
        response,
        MAX_RESPONSE_BYTES,
        this.requestTimeoutMs,
        () => attempt.responseSettled(response),
        this.cancellationTimer,
      );
      if (!this.current()) return { outcome: "transient" };
      if (hasPermanentTargetCode(error)) {
        return { outcome: "permanent_invalid_target" };
      }
      return { outcome: "configuration" };
    } catch (error) {
      void error;
      return { outcome: "transient" };
    }
  }

  private getCredentials(): ServiceAccount | null {
    if (!this.current()) return null;
    if (this.credentials !== undefined) return this.credentials;
    this.credentials = parseServiceAccount(this.source);
    return this.credentials;
  }

  private async getAccessToken(
    credentials: ServiceAccount,
    attempt: FcmIoAttempt,
  ): Promise<string | FcmSendResult> {
    if (!this.current()) return { outcome: "configuration" };
    if (
      this.accessToken !== null &&
      this.accessToken.expiresAt - TOKEN_REFRESH_SKEW_MS > this.now()
    ) {
      return this.accessToken.value;
    }
    const assertion = await createAssertion(
      credentials,
      this.now,
      () => this.current(),
    );
    if (!this.current() || assertion === null) {
      return { outcome: "configuration" };
    }
    let response: Response;
    try {
      response = await this.boundedFetch(attempt, false, credentials.tokenUri, {
        method: "POST",
        headers: { "content-type": "application/x-www-form-urlencoded" },
        body: new URLSearchParams({
          grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
          assertion,
        }).toString(),
      });
    } catch (error) {
      return {
        outcome: error instanceof StaleFcmCredentialError
          ? "configuration"
          : "transient",
      };
    }
    if (!this.current()) {
      // A held/rejected body cancellation is still admitted I/O. Preserve
      // unknown debt unless the cancellation actually finishes.
      const cancelled = await cancelResponse(response, this.requestTimeoutMs, () => attempt.responseSettled(response), this.cancellationTimer);
      return { outcome: cancelled ? "configuration" : "transient" };
    }
    const knownTransient = oauthTransient(response, this.now());
    if (knownTransient !== null) {
      try {
        await discardBounded(
          response,
          MAX_RESPONSE_BYTES,
          this.requestTimeoutMs,
          () => attempt.responseSettled(response),
          this.cancellationTimer,
        );
      } catch (error) {
        void error;
      }
      return this.current() ? knownTransient : { outcome: "transient" };
    }
    let value: unknown;
    try {
      value = await readBoundedJson(
        response,
        MAX_RESPONSE_BYTES,
        this.requestTimeoutMs,
        () => attempt.responseSettled(response),
        this.cancellationTimer,
      );
    } catch (error) {
      void error;
      return { outcome: "transient" };
    }
    if (!this.current()) return { outcome: "configuration" };
    if (!response.ok || value === null || typeof value !== "object") {
      return { outcome: "configuration" };
    }
    const accessToken = Reflect.get(value, "access_token");
    const expiresIn = Reflect.get(value, "expires_in");
    if (
      typeof accessToken !== "string" ||
      accessToken.length < 1 ||
      accessToken.length > 8_192 ||
      typeof expiresIn !== "number" ||
      !Number.isSafeInteger(expiresIn) ||
      expiresIn < 60 ||
      expiresIn > 7_200
    ) return { outcome: "configuration" };
    this.accessToken = {
      value: accessToken,
      expiresAt: this.now() + expiresIn * 1_000,
    };
    return accessToken;
  }

  private async boundedFetch(
    attempt: FcmIoAttempt,
    message: boolean,
    input: RequestInfo | URL,
    init: RequestInit,
  ): Promise<Response> {
    const controller = new AbortController();
    let late = false;
    let rejectTimeout: ((reason: Error) => void) | undefined;
    const timedOut = new Promise<never>((_resolve, reject) => {
      rejectTimeout = reject;
    });
    const timeout = setTimeout(() => {
      late = true;
      controller.abort();
      rejectTimeout!(new Error("request_timed_out"));
    }, this.requestTimeoutMs);
    try {
      if (!this.current()) throw new StaleFcmCredentialError();
      const ticket = attempt.begin(message);
      const pending = Promise.resolve(this.fetcher(input, { ...init, signal: controller.signal })).then(
        (response) => {
          attempt.received(ticket, response, message);
          if (late) void cancelResponse(response, this.requestTimeoutMs, () => attempt.responseSettled(response), this.cancellationTimer);
          return response;
        },
        (error: unknown) => { attempt.fetchRejected(ticket); throw error; },
      );
      return await Promise.race([pending, timedOut]);
    } finally {
      clearTimeout(timeout);
    }
  }
}

class StaleFcmCredentialError extends Error {}

export function parseFcmCredentialRevision(value: unknown): number | null {
  return typeof value === "string" && /^[1-9]\d{0,8}$/.test(value)
    ? Number(value)
    : null;
}

async function cancelResponse(
  response: Response,
  timeoutMs: number,
  onSettled: () => void,
  schedule: FcmCancellationTimer,
): Promise<boolean> {
  if (response.body === null) { onSettled(); return true; }
  let cancelTimer: (() => void) | undefined;
  try {
    return await Promise.race([
      response.body.cancel().then(() => { onSettled(); return true; }, () => false),
      new Promise<boolean>((resolve) => {
        cancelTimer = schedule(() => resolve(false), timeoutMs);
      }),
    ]);
  } catch (error) {
    void error;
    return false;
  } finally {
    cancelTimer?.();
  }
}

function parseAndroidPackageName(value: unknown): FcmAndroidPackage | null {
  if (value === undefined) return PUBLIC_ANDROID_PACKAGE;
  if (value === PUBLIC_ANDROID_PACKAGE || value === STAGING_ANDROID_PACKAGE) {
    return value;
  }
  return null;
}

function fcmTransient(
  response: Response,
  now: number,
): FcmSendResult | null {
  if (
    response.status !== 408 &&
    response.status !== 425 &&
    response.status !== 429 &&
    response.status < 500
  ) return null;
  return responseTransient(response, now);
}

function oauthTransient(
  response: Response,
  now: number,
): FcmSendResult | null {
  if (response.status !== 429 && response.status < 500) return null;
  return responseTransient(response, now);
}

function responseTransient(response: Response, now: number): FcmSendResult {
  if (response.status === 429) {
    return {
      outcome: "transient",
      scope: "provider",
      floor: "quota",
      ...providerDeadline(response, now),
    };
  }
  if (response.status === 503) {
    return {
      outcome: "transient",
      scope: "provider",
      floor: "standard",
      ...providerDeadline(response, now),
    };
  }
  return { outcome: "transient" };
}

function providerDeadline(
  response: Response,
  now: number,
): { providerNotBefore?: number } {
  const parsed = parseRetryAfter(response.headers.get("retry-after"), now);
  return parsed === null ? {} : { providerNotBefore: parsed };
}

// Retry-After accepts digits only (no sign or fraction), or exact IMF-fixdate.
// Seconds arithmetic saturates at Number.MAX_SAFE_INTEGER. A valid past date is
// kept. Every date field and weekday must match the same real UTC instant.
function parseRetryAfter(value: string | null, now: number): number | null {
  if (value === null || !Number.isSafeInteger(now) || now < 0) return null;
  if (/^\d+$/.test(value)) {
    const significant = value.replace(/^0+/, "") || "0";
    if (significant.length > 13) return Number.MAX_SAFE_INTEGER;
    const seconds = Number(significant);
    if (!Number.isSafeInteger(seconds)) return Number.MAX_SAFE_INTEGER;
    return saturatingAdd(now, seconds * 1_000);
  }
  const match =
    /^(Mon|Tue|Wed|Thu|Fri|Sat|Sun), (\d{2}) (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT$/
      .exec(
        value,
      );
  if (match === null) return null;
  const weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
  const months = [
    "Jan",
    "Feb",
    "Mar",
    "Apr",
    "May",
    "Jun",
    "Jul",
    "Aug",
    "Sep",
    "Oct",
    "Nov",
    "Dec",
  ];
  const day = Number(match[2]);
  const month = months.indexOf(match[3]!);
  const year = Number(match[4]);
  const hour = Number(match[5]);
  const minute = Number(match[6]);
  const second = Number(match[7]);
  if (
    day < 1 ||
    day > 31 ||
    month < 0 ||
    hour > 23 ||
    minute > 59 ||
    second > 59
  ) return null;
  const date = new Date(0);
  date.setUTCHours(hour, minute, second, 0);
  date.setUTCFullYear(year, month, day);
  const timestamp = date.getTime();
  if (
    !Number.isSafeInteger(timestamp) ||
    date.getUTCFullYear() !== year ||
    date.getUTCMonth() !== month ||
    date.getUTCDate() !== day ||
    date.getUTCHours() !== hour ||
    date.getUTCMinutes() !== minute ||
    date.getUTCSeconds() !== second ||
    weekdays[date.getUTCDay()] !== match[1]
  ) return null;
  return timestamp;
}

function saturatingAdd(left: number, right: number): number {
  if (!Number.isSafeInteger(right) || right < 0) return Number.MAX_SAFE_INTEGER;
  return left > Number.MAX_SAFE_INTEGER - right
    ? Number.MAX_SAFE_INTEGER
    : left + right;
}

function parseServiceAccount(source: string): ServiceAccount | null {
  if (new TextEncoder().encode(source).byteLength > MAX_CREDENTIAL_BYTES) {
    return null;
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(source);
  } catch (error) {
    void error;
    return null;
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    return null;
  }
  const projectId = Reflect.get(parsed, "project_id");
  const clientEmail = Reflect.get(parsed, "client_email");
  const privateKey = Reflect.get(parsed, "private_key");
  const tokenUri = Reflect.get(parsed, "token_uri");
  if (
    typeof projectId !== "string" ||
    !/^[a-z][a-z0-9-]{4,61}[a-z0-9]$/.test(projectId) ||
    typeof clientEmail !== "string" ||
    clientEmail.length > 320 ||
    !clientEmail.endsWith(".iam.gserviceaccount.com") ||
    typeof privateKey !== "string" ||
    new TextEncoder().encode(privateKey).byteLength > MAX_PRIVATE_KEY_BYTES ||
    typeof tokenUri !== "string" ||
    tokenUri !== OAUTH_ENDPOINT
  ) return null;
  return { projectId, clientEmail, privateKey, tokenUri };
}

async function createAssertion(
  credentials: ServiceAccount,
  now: () => number,
  isCurrent: () => boolean,
): Promise<string | null> {
  const issuedAt = Math.floor(now() / 1_000);
  const header = base64Url(new TextEncoder().encode(JSON.stringify({
    alg: "RS256",
    typ: "JWT",
  })));
  const claims = base64Url(new TextEncoder().encode(JSON.stringify({
    iss: credentials.clientEmail,
    scope: OAUTH_SCOPE,
    aud: credentials.tokenUri,
    iat: issuedAt,
    exp: issuedAt + 3_600,
  })));
  const unsigned = `${header}.${claims}`;
  try {
    const key = await crypto.subtle.importKey(
      "pkcs8",
      pemBytes(credentials.privateKey),
      { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
      false,
      ["sign"],
    );
    if (!isCurrent()) return null;
    const signature = await crypto.subtle.sign(
      "RSASSA-PKCS1-v1_5",
      key,
      new TextEncoder().encode(unsigned),
    );
    if (!isCurrent()) return null;
    return `${unsigned}.${base64Url(new Uint8Array(signature))}`;
  } catch (error) {
    void error;
    return null;
  }
}

function pemBytes(value: string): Uint8Array {
  const match =
    /^-----BEGIN PRIVATE KEY-----\n([A-Za-z0-9+/=\n]+)\n-----END PRIVATE KEY-----\n?$/
      .exec(value);
  if (match === null) throw new Error("invalid_private_key");
  const binary = atob(match[1]!.replaceAll("\n", ""));
  return Uint8Array.from(binary, (character) => character.charCodeAt(0));
}

function base64Url(value: Uint8Array): string {
  let binary = "";
  for (const byte of value) binary += String.fromCharCode(byte);
  return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replace(
    /=+$/,
    "",
  );
}

function validFid(value: string): boolean {
  return /^[cdef][A-Za-z0-9_-]{21}$/.test(value);
}

function validWake(value: WakePayload | MailboxWake | ServerAlertPayload): boolean {
  if ("event" in value) return validServerAlert(value);
  if ("v" in value) return value.v === 1 && /^gw-[A-Za-z0-9_-]{1,80}$/.test(value.binding) && /^[0-9a-f]{32}$/.test(value.device) && Number.isSafeInteger(value.epoch) && value.epoch > 0 && Number.isSafeInteger(value.cursor) && value.cursor > 0;
  return value.eventType === "unbound_relay_event" &&
    [value.gatewayId, value.channelId, value.eventId].every(
      (item) =>
        typeof item === "string" &&
        item.length > 0 &&
        item.length <= MAX_RELAY_ID_CHARACTERS,
    ) && Number.isSafeInteger(value.cursor) && value.cursor >= 0;
}

function hasPermanentTargetCode(value: unknown): boolean {
  if (value === null || typeof value !== "object") return false;
  const error = Reflect.get(value, "error");
  if (error === null || typeof error !== "object") return false;
  const details = Reflect.get(error, "details");
  return Array.isArray(details) && details.some((detail) =>
    detail !== null &&
    typeof detail === "object" &&
    Reflect.get(detail, "errorCode") === "UNREGISTERED"
  );
}

async function readBoundedJson(
  response: Response,
  maximumBytes: number,
  timeoutMs: number,
  onSettled: () => void,
  schedule: FcmCancellationTimer,
): Promise<unknown | null> {
  const bytes = await readBounded(response, maximumBytes, timeoutMs, onSettled, schedule);
  if (bytes === null || bytes.byteLength === 0) return null;
  try {
    return JSON.parse(
      new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes),
    );
  } catch (error) {
    void error;
    return null;
  }
}

async function discardBounded(
  response: Response,
  maximumBytes: number,
  timeoutMs: number,
  onSettled: () => void,
  schedule: FcmCancellationTimer,
): Promise<void> {
  const bytes = await readBounded(response, maximumBytes, timeoutMs, onSettled, schedule);
  if (bytes === null) throw new Error("response_unavailable");
}

async function readBounded(
  response: Response,
  maximumBytes: number,
  timeoutMs: number,
  onSettled: () => void,
  schedule: FcmCancellationTimer,
): Promise<Uint8Array | null> {
  if (response.body === null) { onSettled(); return new Uint8Array(); }
  const reader = response.body.getReader();
  const chunks: Uint8Array[] = [];
  let length = 0;
  let didTimeOut = false;
  let cancellation: Promise<boolean> | undefined;
  const cancel = () => cancellation ??= cancelReader(reader, timeoutMs, onSettled, schedule);
  let rejectTimeout: ((reason: Error) => void) | undefined;
  const timeoutError = new Error("response_timed_out");
  const timedOut = new Promise<never>((_resolve, reject) => {
    rejectTimeout = reject;
  });
  const timeout = setTimeout(() => {
    didTimeOut = true;
    rejectTimeout!(timeoutError);
    void cancel();
  }, timeoutMs);
  try {
    while (true) {
      const next = await Promise.race([reader.read(), timedOut]);
      if (didTimeOut) throw timeoutError;
      if (next.done) { onSettled(); break; }
      length += next.value.byteLength;
      if (length > maximumBytes) {
        await cancel();
        return null;
      }
      chunks.push(next.value);
    }
  } catch (error) {
    await cancel();
    throw error;
  } finally {
    clearTimeout(timeout);
  }
  const result = new Uint8Array(length);
  let offset = 0;
  for (const chunk of chunks) {
    result.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return result;
}

async function cancelReader(reader: ReadableStreamDefaultReader<Uint8Array>, timeoutMs: number, onSettled: () => void, schedule: FcmCancellationTimer): Promise<boolean> {
  let cancelTimer: (() => void) | undefined;
  try {
    const completion = reader.cancel().then(() => { onSettled(); return true; }, () => false);
    return await Promise.race([completion, new Promise<boolean>((resolve) => {
      cancelTimer = schedule(() => resolve(false), timeoutMs);
    })]);
  } catch (error) { void error; return false; }
  finally { cancelTimer?.(); }
}

/** Class is sender context only: shipped Android requires the exact data keys. */
export async function wakeCollapseKey(
  payload: WakePayload | MailboxWake | ServerAlertPayload,
  eventClass: Exclude<NotifyClass, "silent">,
): Promise<string> {
  const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(
    JSON.stringify("event" in payload ? ["unbound-server-alert:v1", payload.binding, payload.event, payload.time] : "v" in payload ? ["unbound-e2e-wake:v1", payload.binding, payload.device, payload.epoch, eventClass] : [payload.gatewayId, payload.channelId, eventClass]),
  ));
  return "hermes_" + Array.from(new Uint8Array(hash), (byte) =>
    byte.toString(16).padStart(2, "0")).join("");
}
