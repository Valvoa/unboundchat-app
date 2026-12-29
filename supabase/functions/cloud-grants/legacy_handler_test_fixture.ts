// SPDX-License-Identifier: MIT
// Historical migration fixture only. Never imported by a deployed entrypoint.
import { readBoundedJson, RequestBodyError } from "../_shared/request_body.ts";
import { verifyRevenueCatWebhookSignature } from "../_shared/revenuecat_billing.ts";
import { verifyWebhookBearer } from "../revenuecat-webhook/handler.ts";
import { type CatalogEntry, planForEvent, servicePolicy } from "./policy.ts";

export function b64(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll(
    "/",
    "_",
  ).replace(/=+$/, "");
}
export function bytes(value: string): Uint8Array<ArrayBuffer> {
  if (!/^[A-Za-z0-9_-]+$/.test(value)) throw new Error("cloud_encoding");
  const result = Uint8Array.from(
    atob(value.replaceAll("-", "+").replaceAll("_", "/")),
    (c) => c.charCodeAt(0),
  );
  if (b64(result) !== value) throw new Error("cloud_encoding");
  return result;
}
export async function hash(value: string): Promise<string> {
  const digest = new Uint8Array(
    await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value)),
  );
  return [...digest].map((x) => x.toString(16).padStart(2, "0")).join("");
}

export interface Challenge {
  challenge_id: string;
  message: string;
  device_key: string;
  action: string;
  data: Record<string, unknown>;
}
export interface GrantContext {
  family_id: string;
  member_id: string;
  device_key: string;
  grant_version: number;
  plan: "free" | "personal" | "family" | "legacy_pro";
  paid_until: number;
  revoked_at: number;
}
export interface CloudStore {
  challenge(
    key: string,
    action: string,
    data: Record<string, unknown>,
    payload: string,
    nonce: string,
  ): Promise<unknown>;
  readChallenge(id: string): Promise<Challenge | null>;
  consume(
    id: string,
  ): Promise<GrantContext | { status: string; verification_id?: string }>;
  billing(data: Record<string, unknown>): Promise<string>;
  transfer(
    sources: string[],
  ): Promise<(GrantContext & { purchase_hash: string }) | null>;
}
export interface CloudDependencies {
  store: CloudStore;
  /** Upload receipt to RC with the BACKEND-created identity; no arbitrary lookup. */
  receipt: (verificationId: string, receipt: string) => Promise<void>;
  sign: (message: Uint8Array) => Promise<Uint8Array>;
  keyId: string;
  webhookAuth: string;
  webhookSecret: string;
  appIds: ReadonlySet<string>;
  catalog: CatalogEntry[];
  now?: () => number;
  log: (
    outcome: string,
    code: string,
    durationMs: number,
    operation?: string,
  ) => void;
}

const actions = new Set([
  "enroll",
  "purchase",
  "invite",
  "join",
  "revoke_member",
  "revoke_device",
  "cancel_invite",
  "grant",
]);
const enc = new TextEncoder();

function record(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new Error("cloud_request_invalid");
  }
  return value as Record<string, unknown>;
}
function string(value: unknown, max = 4096): string {
  if (typeof value !== "string" || !value.length || value.length > max) {
    throw new Error("cloud_request_invalid");
  }
  return value;
}
function integer(value: unknown): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0) {
    throw new Error("cloud_request_invalid");
  }
  return value;
}

/** Distinct endpoint leaves the legacy signed-in Pro webhook untouched. */
async function webhook(req: Request, deps: CloudDependencies, now: number) {
  // Read once: HMAC covers the exact bounded bytes, not re-serialized JSON.
  const { readBoundedBytes } = await import("../_shared/request_body.ts");
  const raw = await readBoundedBytes(req, 64 * 1024);
  if (
    !deps.webhookAuth || !deps.webhookSecret ||
    !await verifyWebhookBearer(
      req.headers.get("authorization"),
      deps.webhookAuth,
    ) ||
    !await verifyRevenueCatWebhookSignature(
      raw,
      req.headers.get("x-revenuecat-webhook-signature"),
      deps.webhookSecret,
      now * 1000,
    )
  ) {
    throw new Error("cloud_webhook_auth");
  }
  const e = record(
    record(JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(raw)))
      .event,
  );
  if (
    !deps.appIds.has(string(e.app_id, 200)) ||
    (e.environment !== "PRODUCTION" &&
      !(e.type === "TRANSFER" && e.environment == null))
  ) throw new Error("cloud_webhook_scope");
  const timestamp = integer(e.event_timestamp_ms);
  if (timestamp <= 0 || timestamp > now * 1000 + 60000) {
    throw new Error("cloud_webhook_time");
  }
  const eventHash = await hash(string(e.id, 200));
  if (e.type === "TRANSFER") {
    const sources = Array.isArray(e.transferred_from)
      ? e.transferred_from.filter((x) => typeof x === "string") as string[]
      : [];
    const destinations = Array.isArray(e.transferred_to)
      ? e.transferred_to.filter((x) =>
        typeof x === "string" && x.startsWith("$RCAnonymousID:")
      ) as string[]
      : [];
    if (sources.length > 20 || destinations.length !== 1) {
      throw new Error("cloud_transfer_scope");
    }
    const source = await deps.store.transfer(sources);
    if (!source) throw new Error("cloud_transfer_pending");
    return {
      status: await deps.store.billing({
        ...source,
        verification_id: destinations[0],
        event_hash: eventHash,
        identity_hash: await hash(destinations[0]!),
        observed_ms: timestamp,
        revoked: source.revoked_at > 0,
        transfer_only: true,
      }),
    };
  }
  if (
    ![
      "INITIAL_PURCHASE",
      "RENEWAL",
      "PRODUCT_CHANGE",
      "UNCANCELLATION",
      "CANCELLATION",
      "BILLING_ISSUE",
      "EXPIRATION",
      "SUBSCRIPTION_PAUSED",
      "REFUND",
      "SUBSCRIPTION_REVOKED",
    ].includes(string(e.type, 60))
  ) {
    throw new Error("cloud_webhook_type");
  }
  const plan = planForEvent(e, deps.catalog);
  const revoked = e.type === "REFUND" || e.type === "SUBSCRIPTION_REVOKED" ||
    (e.type === "CANCELLATION" && e.cancel_reason === "CUSTOMER_SUPPORT");
  const paidUntilMs = Math.max(
    integer(e.expiration_at_ms),
    e.grace_period_expiration_at_ms == null
      ? 0
      : integer(e.grace_period_expiration_at_ms),
  );
  return {
    status: await deps.store.billing({
      verification_id: string(e.app_user_id, 200),
      identity_hash: await hash(string(e.app_user_id, 200)),
      purchase_hash: await hash(
        `${e.app_id}\n${string(e.store, 40)}\n${
          string(e.original_transaction_id, 512)
        }`,
      ),
      event_hash: eventHash,
      observed_ms: timestamp,
      plan,
      paid_until: Math.floor(paidUntilMs / 1000),
      revoked,
      reactivate: ["INITIAL_PURCHASE", "RENEWAL"].includes(String(e.type)) &&
        paidUntilMs > timestamp,
    }),
  };
}

export function createCloudGrantsHandler(deps: CloudDependencies) {
  return async (req: Request): Promise<Response> => {
    const started = performance.now();
    let operation = "request";
    const now = (deps.now ?? (() => Math.floor(Date.now() / 1000)))();
    deps.log("started", "cloud_request", 0);
    try {
      if (req.method !== "POST") throw new Error("cloud_method");
      const route = new URL(req.url).pathname.split("/").at(-1);
      let result: unknown;
      if (route === "webhook") {
        operation = "webhook";
        result = await webhook(req, deps, now);
      } else {
        const input = record(await readBoundedJson(req, 64 * 1024));
        if (route === "challenge") {
          const action = string(input.action, 40);
          const key = string(input.device_key, 43);
          if (!actions.has(action) || bytes(key).length !== 32) {
            throw new Error("cloud_request_invalid");
          }
          operation = action;
          const data = record(input.data);
          // Invite values never enter durable storage: only their hashes do.
          if (
            action === "join" || action === "invite" ||
            action === "cancel_invite"
          ) {
            const token = string(data.token, 43);
            if (bytes(token).length !== 32) {
              throw new Error("cloud_invite_invalid");
            }
            delete data.token;
            data.token_hash = await hash(token);
          }
          // Receipt bytes are NOT stored in a challenge or in the database.
          if (action === "purchase") {
            if (
              Object.keys(data).length !== 1 ||
              typeof data.receipt_hash !== "string" ||
              !/^[0-9a-f]{64}$/.test(data.receipt_hash)
            ) throw new Error("cloud_receipt_invalid");
          }
          const payload = b64(enc.encode(JSON.stringify(data)));
          // Only explicitly permitted fields persist. Never accept labels/content.
          const fields: Record<string, string[]> = {
            enroll: [],
            grant: [],
            purchase: ["receipt_hash"],
            invite: ["token_hash", "member_id"],
            join: ["token_hash"],
            cancel_invite: ["token_hash"],
            revoke_member: ["member_id"],
            revoke_device: ["device_key"],
          };
          if (Object.keys(data).some((k) => !fields[action]!.includes(k))) {
            throw new Error("cloud_request_invalid");
          }
          result = await deps.store.challenge(
            key,
            action,
            data,
            payload,
            b64(crypto.getRandomValues(new Uint8Array(32))),
          );
        } else if (route === "prove") {
          const id = string(input.challenge_id, 36);
          const challenge = await deps.store.readChallenge(id);
          if (!challenge) throw new Error("cloud_challenge_expired");
          operation = challenge.action;
          const publicKey = await crypto.subtle.importKey(
            "raw",
            bytes(challenge.device_key),
            "Ed25519",
            false,
            ["verify"],
          );
          const signature = bytes(string(input.signature, 86));
          if (
            signature.length !== 64 ||
            !await crypto.subtle.verify(
              "Ed25519",
              publicKey,
              signature,
              enc.encode(challenge.message),
            )
          ) throw new Error("cloud_device_proof");
          let receipt: string | undefined;
          if (challenge.action === "purchase") {
            receipt = string(input.receipt, 48 * 1024);
            if (await hash(receipt) !== challenge.data.receipt_hash) {
              throw new Error("cloud_receipt_invalid");
            }
          }
          const context = await deps.store.consume(id);
          if (
            "verification_id" in context && context.verification_id && receipt
          ) {
            await deps.receipt(context.verification_id, receipt);
            result = { status: "pending" }; // Only the authenticated webhook grants paid service.
          } else if ("family_id" in context) {
            const policy = servicePolicy(context, now);
            const payload = {
              v: 1,
              iss: "unboundchat",
              aud: "unbound-cloud",
              family_id: context.family_id,
              member_id: context.member_id,
              device_key: context.device_key,
              grant_version: context.grant_version,
              plan: context.plan,
              iat: now,
              paid_until: context.paid_until,
              ...policy,
            };
            const header = b64(
              enc.encode(
                JSON.stringify({
                  alg: "EdDSA",
                  typ: "UBC-GRANT",
                  kid: deps.keyId,
                }),
              ),
            );
            const body = b64(enc.encode(JSON.stringify(payload)));
            const message = `${header}.${body}`;
            result = {
              grant: `${message}.${b64(await deps.sign(enc.encode(message)))}`,
            };
          } else result = context;
        } else throw new Error("cloud_route");
      }
      const status = record(result).status;
      deps.log(
        "ok",
        typeof status === "string" &&
          [
            "applied",
            "duplicate",
            "stale",
            "unclaimed",
            "pending",
            "ok",
            "revoked",
          ].includes(status)
          ? `cloud_${status}`
          : "cloud_request_ok",
        performance.now() - started,
        operation,
      );
      return Response.json(result);
    } catch (error) {
      // Raw errors can contain receipts, SQL data or upstream bodies.
      const message = error instanceof Error ? error.message : "";
      const code =
        error instanceof RequestBodyError || error instanceof SyntaxError
          ? "cloud_request_invalid"
          : /^cloud_[a-z_]{1,50}$/.test(message)
          ? message
          : "cloud_request_failed";
      const timedOut = error instanceof DOMException &&
        (error.name === "TimeoutError" || error.name === "AbortError");
      deps.log(
        timedOut ? "timedOut" : "failed",
        timedOut ? "cloud_upstream_timeout" : code,
        performance.now() - started,
        operation,
      );
      return Response.json({
        error_code: timedOut ? "cloud_upstream_timeout" : code,
      }, {
        status: error instanceof RequestBodyError &&
            error.code === "REQUEST_TOO_LARGE"
          ? 413
          : timedOut
          ? 504
          : [
              "cloud_request_failed",
              "cloud_transfer_pending",
              "cloud_database_failed",
              "cloud_receipt_verification_failed",
            ].includes(code)
          ? 503
          : 400,
      });
    }
  };
}
