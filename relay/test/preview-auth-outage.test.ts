// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { afterEach, expect, it, vi } from "vitest";
import { createRelayWorker } from "../src/index";
import type { AccountVerification } from "../src/auth";
import { enrollGateway } from "./helpers";
import { fixtureClientIp } from "./stock-fixture";

afterEach(() => vi.restoreAllMocks());

it.each([
  { ok: false, status: 503, code: "auth_unavailable", retryAfter: 7 },
  { ok: false, status: 503, code: "auth_unavailable" },
  { ok: false, status: 401, code: "unauthorized" },
] satisfies AccountVerification[])("preserves preview mint verification $status/$code", async (verification) => {
  const gateway = await enrollGateway();
  const worker = createRelayWorker(async () => verification);
  const logs = vi.spyOn(console, "log");
  const response = await worker.fetch(new Request(
    `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/devices/${crypto.randomUUID()}/preview-credential`,
    { method: "POST", headers: { authorization: "Bearer synthetic", "cf-connecting-ip": fixtureClientIp(gateway.accountId) } },
  ), { ...env, RELAY_PREVIEW_KEYS: JSON.stringify({ active: "k1", keys: { k1: btoa("x".repeat(32)) } }) });
  expect(response.status).toBe(verification.status);
  expect(await response.json()).toEqual({ error: verification.code });
  expect(response.headers.get("retry-after")).toBe("retryAfter" in verification ? String(verification.retryAfter) : null);
  expect(response.headers.get("cache-control")).toBe("no-store");
  const reason = verification.status === 503 ? "operation_unavailable" : "account_inactive";
  expect(response.headers.get("x-hermes-preview-reason")).toBe(reason);
  expect(logs).toHaveBeenCalledWith(JSON.stringify({ kind: "hermes_preview_refusal", route: "credential", reason, status: verification.status }));
});
