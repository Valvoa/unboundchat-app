// SPDX-License-Identifier: MIT
import { requireSupabaseSecretKey } from "../_shared/supabase_secret.ts";
import { createOperatorClient } from "../_shared/operator_client.ts";
import { authenticateAccount } from "./account_auth.ts";
import { createAccountGrantsHandler } from "./account_handler.ts";
import { bytes } from "./handler.ts";
import { revenueCatWebhookHandler } from "../revenuecat-webhook/runtime.ts";

function log(outcome: string, code: string, duration: number) {
  console.log(JSON.stringify({
    event: `cloud.account.${outcome}`,
    code,
    error_type: outcome === "timedOut"
      ? "TimeoutError"
      : outcome === "failed"
      ? "CloudGrantError"
      : "none",
    duration_ms: Math.round(duration),
  }));
}

const SUPABASE_SECRET_KEY = requireSupabaseSecretKey();
const db = createOperatorClient(
  Deno.env.get("SUPABASE_URL") ?? "",
  SUPABASE_SECRET_KEY,
  () => log("failed", "cloud_database_key_missing", 0),
);
let handler: (req: Request) => Promise<Response>;
if (!db) {
  handler = () =>
    Promise.resolve(
      Response.json({ error_code: "cloud_database_key_missing" }, {
        status: 503,
      }),
    );
} else {
  // Import lazily: a missing signer must leave both dormant routes and the
  // independently configured legacy billing webhook available to diagnose.
  let key: Promise<CryptoKey> | undefined;
  let lastControls = "";
  async function observeRollout() {
    const { data, error } = await db!.rpc("cloud_rollout_state").retry(false);
    if (
      error || typeof data?.account_grants_enabled !== "boolean" ||
      typeof data?.retention_delete_enabled !== "boolean"
    ) throw new Error("cloud_rollout_unavailable");
    const controls = JSON.stringify({
      account_grants_enabled: data.account_grants_enabled,
      retention_delete_enabled: data.retention_delete_enabled,
    });
    if (controls !== lastControls) {
      console.log(
        JSON.stringify({
          event: "cloud.rollout.observed",
          code: "cloud_rollout_state",
          ...JSON.parse(controls),
        }),
      );
      lastControls = controls;
    }
  }
  try {
    await observeRollout();
  } catch (error) {
    log("failed", "cloud_rollout_unavailable", 0);
  }
  const accountHandler = createAccountGrantsHandler({
    keyId: Deno.env.get("CLOUD_GRANT_KEY_ID")?.trim() ?? "",
    async authenticate(req) {
      const account = await authenticateAccount(db, req);
      if (account) await observeRollout();
      return account;
    },
    async rpc(name, args) {
      const response = await db.rpc(name, args).retry(false);
      if (response.error) {
        const code = response.error.message;
        throw new Error(
          /^cloud_[a-z_]{1,50}$/.test(code) ? code : "cloud_database_failed",
        );
      }
      return response.data;
    },
    async sign(message) {
      const encoded = Deno.env.get("CLOUD_GRANT_SIGNING_KEY_PKCS8")?.trim();
      if (!encoded || !Deno.env.get("CLOUD_GRANT_KEY_ID")?.trim()) {
        throw new Error("cloud_signer_missing");
      }
      key ??= crypto.subtle.importKey(
        "pkcs8",
        bytes(encoded),
        "Ed25519",
        false,
        ["sign"],
      );
      return new Uint8Array(
        await crypto.subtle.sign("Ed25519", await key, new Uint8Array(message)),
      );
    },
    log,
  });
  handler = (req) =>
    new URL(req.url).pathname.endsWith("/webhook")
      ? revenueCatWebhookHandler(req)
      : accountHandler(req);
}
Deno.serve(handler);
