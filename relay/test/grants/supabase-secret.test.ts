// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { afterEach, expect, it, vi } from "vitest";
import { currentGrantAuthority, readRelayGrant } from "../../src/grants/relay-grant";
import { paidCloudGrant, signCloudGrant } from "../cloud-grant-fixture";
import vectors from "../../../test/fixtures/cloud_grant_v1.json";

afterEach(() => vi.restoreAllMocks());

it("sends only the new apikey for the Supabase authority lookup", async () => {
  const key = "sb_secret_SYNTHETIC_SENTINEL";
  const fetcher = vi.spyOn(globalThis, "fetch").mockResolvedValue(Response.json([]));
  await currentGrantAuthority({ ...env, UNBOUND_SUPABASE_SECRET_KEY: key }, paidCloudGrant());
  const headers = new Headers(fetcher.mock.calls[0]![1]?.headers);
  expect(headers.get("apikey")).toBe(key);
  expect(headers.has("authorization")).toBe(false);
});

it.each([undefined, "", "   "])("refuses missing new secret %s without using the legacy binding", async missing => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const fetcher = vi.spyOn(globalThis, "fetch");
  const environment = { ...env, UNBOUND_SUPABASE_SECRET_KEY: "",
    SUPABASE_SERVICE_ROLE_KEY: "LEGACY_SECRET_SENTINEL",
    CLOUD_GRANT_PUBLIC_KEYS: JSON.stringify({ "test-v1": vectors.publicKey }) };
  Reflect.set(environment, "UNBOUND_SUPABASE_SECRET_KEY", missing);
  await expect(currentGrantAuthority(environment, paidCloudGrant())).rejects.toThrow("grant_authority_unavailable");
  expect(fetcher).not.toHaveBeenCalled();
  expect(logs).toHaveBeenCalledWith(JSON.stringify({ code: "cloud.configuration.blocked", errorType: "GrantError", errorCode: "supabase_secret_key_missing" }));
  const grant = paidCloudGrant();
  expect(await readRelayGrant(await signCloudGrant(grant), grant.device_key, environment)).toBeNull();
  expect(fetcher).not.toHaveBeenCalled();
  expect(JSON.stringify(logs.mock.calls)).not.toContain("LEGACY_SECRET_SENTINEL");
});

it.each(["chunks", "single-chunk"])("cancels an oversized %s authority body before reading its tail and diagnoses rejection", async mode => {
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  let pulls = 0;
  const cancel = vi.fn();
  const body = new ReadableStream<Uint8Array>({
    pull(controller) {
      pulls++;
      if (pulls === 1) controller.enqueue(new TextEncoder().encode(" ".repeat(mode === "single-chunk" ? 100_000 : 4096)));
      else if (pulls === 2) controller.enqueue(new TextEncoder().encode(" "));
      else controller.close();
    },
    cancel,
  }, { highWaterMark: 0 });
  vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response(body));
  const grant = paidCloudGrant();
  expect(await readRelayGrant(await signCloudGrant(grant), grant.device_key, {
    ...env,
    UNBOUND_SUPABASE_SECRET_KEY: "sb_secret_SYNTHETIC_SENTINEL",
    CLOUD_GRANT_PUBLIC_KEYS: JSON.stringify({ "test-v1": vectors.publicKey }),
  })).toBeNull();
  expect(pulls).toBe(mode === "single-chunk" ? 1 : 2);
  expect(cancel).toHaveBeenCalledOnce();
  expect(logs).toHaveBeenCalledWith(JSON.stringify({ code: "cloud.grant.invalid", errorType: "GrantError", errorCode: "grant_authority_unavailable" }));
});

it("accepts exactly 4096 characters with split multibyte UTF-8 and releases the stream", async () => {
  const json = JSON.stringify([{ ignored: "é".repeat(1000) }]);
  const bytes = new TextEncoder().encode(json.padEnd(4096, " "));
  const body = new ReadableStream<Uint8Array>({
    start(controller) {
      // Split the first two-byte character between chunks.
      const split = new TextEncoder().encode('[{"ignored":"').length + 1;
      controller.enqueue(bytes.slice(0, split));
      controller.enqueue(bytes.slice(split));
      controller.close();
    },
  });
  vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response(body));
  expect(await currentGrantAuthority({ ...env, UNBOUND_SUPABASE_SECRET_KEY: "sb_secret_SYNTHETIC_SENTINEL" }, paidCloudGrant())).toEqual({ version: 0, memberActive: false, deviceActive: false, paid: false });
  expect(body.locked).toBe(false);
});
