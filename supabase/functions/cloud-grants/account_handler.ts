// SPDX-License-Identifier: MIT
import { readBoundedJson, RequestBodyError } from "../_shared/request_body.ts";
import { b64, bytes, type Challenge, type GrantContext } from "./handler.ts";
import { servicePolicy } from "./policy.ts";
import { SessionAuthUnavailable } from "../_shared/live_session.ts";

export interface AccountGrantDependencies {
  // Must validate with Auth.getUser(jwt), never a decoded JWT or request ID.
  authenticate(request: Request): Promise<string | null>;
  rpc(name: string, args: Record<string, unknown>): Promise<unknown>;
  sign(message: Uint8Array): Promise<Uint8Array>;
  keyId: string;
  now?: () => number;
  log(outcome: string, code: string, duration: number): void;
}

const enc = new TextEncoder();
function object(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new Error("cloud_request_invalid");
  }
  return value as Record<string, unknown>;
}
function text(value: unknown, pattern: RegExp): string {
  if (typeof value !== "string" || !pattern.test(value)) {
    throw new Error("cloud_request_invalid");
  }
  return value;
}
function exactKeys(input: Record<string, unknown>, allowed: string[]) {
  if (Object.keys(input).some((key) => !allowed.includes(key))) {
    throw new Error("cloud_request_invalid");
  }
}

export function createAccountGrantsHandler(deps: AccountGrantDependencies) {
  return async (req: Request): Promise<Response> => {
    const started = performance.now();
    deps.log("started", "cloud_account_request", 0);
    try {
      if (req.method !== "POST") throw new Error("cloud_method");
      const account = await deps.authenticate(req);
      if (!account) throw new Error("cloud_account_required");
      const input = object(await readBoundedJson(req, 4096));
      const route = new URL(req.url).pathname.split("/").at(-1);
      let result: unknown;
      if (route === "challenge") {
        exactKeys(input, ["action", "device_key", "data"]);
        const action = text(input.action, /^(enroll|grant)$/);
        const key = text(input.device_key, /^[A-Za-z0-9_-]{43}$/);
        if (bytes(key).length !== 32) throw new Error("cloud_device_proof");
        const data = object(input.data);
        exactKeys(data, []);
        result = await deps.rpc("cloud_account_challenge", {
          p_account: account,
          p_key: key,
          p_action: action,
          p_payload: b64(enc.encode("{}")),
          p_nonce: b64(crypto.getRandomValues(new Uint8Array(32))),
        });
      } else if (route === "prove") {
        exactKeys(input, ["challenge_id", "signature"]);
        const id = text(input.challenge_id, /^[0-9a-f-]{36}$/);
        const challenge = await deps.rpc("cloud_read_challenge", {
          p_id: id,
        }) as
          | (Challenge & { account_id: string })
          | null;
        if (!challenge) throw new Error("cloud_challenge_expired");
        if (challenge.account_id !== account) {
          throw new Error("cloud_account_scope");
        }
        const key = await crypto.subtle.importKey(
          "raw",
          bytes(challenge.device_key),
          "Ed25519",
          false,
          ["verify"],
        );
        const signature = bytes(text(input.signature, /^[A-Za-z0-9_-]{86}$/));
        if (
          !await crypto.subtle.verify(
            "Ed25519",
            key,
            signature,
            enc.encode(challenge.message),
          )
        ) {
          throw new Error("cloud_device_proof");
        }
        const context = await deps.rpc("cloud_account_consume", {
          p_account: account,
          p_challenge: id,
        }) as GrantContext | { status: string };
        if ("family_id" in context) {
          const now = (deps.now ?? (() => Math.floor(Date.now() / 1000)))();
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
            ...servicePolicy(context, now),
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
      deps.log("ok", "cloud_account_ok", performance.now() - started);
      return Response.json(result, {
        headers: { "Cache-Control": "no-store" },
      });
    } catch (error) {
      const message = error instanceof Error ? error.message : "";
      const timeout =
        (error instanceof SessionAuthUnavailable && error.timedOut) ||
        (error instanceof DOMException &&
          ["TimeoutError", "AbortError"].includes(error.name));
      const code = timeout
        ? "cloud_upstream_timeout"
        : error instanceof RequestBodyError || error instanceof SyntaxError
        ? "cloud_request_invalid"
        : /^cloud_[a-z_]{1,50}$/.test(message)
        ? message
        : "cloud_request_failed";
      deps.log(
        timeout ? "timedOut" : "failed",
        code,
        performance.now() - started,
      );
      return Response.json({ error_code: code }, {
        status: timeout ? 504 : code === "cloud_account_required" ? 401 : [
            "cloud_database_failed",
            "cloud_request_failed",
            "cloud_signer_missing",
            "cloud_rollout_unavailable",
          ].includes(code)
          ? 503
          : 400,
        headers: { "Cache-Control": "no-store" },
      });
    }
  };
}
