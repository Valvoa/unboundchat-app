// SPDX-License-Identifier: MIT
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import {
  hmacHex,
  legacyInternalProofMessage,
  legacyRichInternalProofMessage,
  signInternalProof,
  signRichInternalProof,
  type InternalProofKeyEnvironment,
  type RichInternalProofInput,
} from "../src/crypto";
import { enrollGateway } from "./helpers";

const key1 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const key2 = Buffer.alloc(32, 2).toString("base64url");
const ring = JSON.stringify({ 1: key1, 2: key2 });
const capabilities = ["typed_text_actions", "typed_text_events", "history_gaps", "transient_status"];
type Gateway = Awaited<ReturnType<typeof enrollGateway>>;

async function proofTarget(): Promise<{ gateway: Gateway; input: RichInternalProofInput }> {
  const gateway = await enrollGateway();
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId,
    deviceGeneration: device.deviceGeneration, expectedRevision: 0, capabilities: ["transient_status"] });
  return { gateway, input: { ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision, acceptedCapabilities: capabilities,
    method: "GET", path: "/v1/live-internal", expiresAt: Math.floor(Date.now() / 1000) + 30 } };
}

function request(input: RichInternalProofInput, proof: string, rich: boolean): Request {
  return new Request(`https://gateway.test${input.path}`, { headers: {
    upgrade: "websocket", "x-unbound-account-id": input.accountId,
    "x-unbound-account-generation": input.accountGeneration,
    "x-unbound-gateway-id": input.gatewayId, "x-unbound-gateway-generation": input.gatewayGeneration,
    "x-unbound-device-id": input.deviceId, "x-unbound-relay-internal-proof": proof,
    "x-unbound-relay-internal-expires": String(input.expiresAt),
    ...(rich ? { "x-unbound-app-protocol": "rich", "x-unbound-device-generation": input.deviceGeneration,
      "x-unbound-capability-revision": String(input.capabilityRevision),
      "x-unbound-accepted-capabilities": input.acceptedCapabilities.join(",") } : {}),
  } });
}

async function withConfiguration<T>(gateway: Gateway, overrides: Partial<InternalProofKeyEnvironment>,
  work: (instance: import("../src/gateway-relay").GatewayRelay) => Promise<T>): Promise<T> {
  return runInDurableObject(gateway.stub, async instance => {
    const bindings = Reflect.get(instance, "env") as InternalProofKeyEnvironment;
    const original = Object.fromEntries(Object.keys(overrides).map(key => [key, Reflect.get(bindings, key)]));
    Object.assign(bindings, overrides);
    try { return await work(instance); }
    finally { Object.assign(bindings, original); }
  });
}

describe("gateway internal proof key consumers", () => {
  it("uses current p2 base and rich proofs without accepting the other protocol or legacy fallback", async () => {
    const { gateway, input } = await proofTarget();
    const base = await signInternalProof(input, env);
    const rich = await signRichInternalProof(input, env);
    expect(await gateway.stub.testInternalProofValid({ ...input, proof: base })).toBe(true);
    expect(await gateway.stub.testRichInternalProofValid({ ...input, proof: rich })).toBe(true);
    expect(await gateway.stub.testRichInternalProofValid({ ...input, proof: base })).toBe(false);
    expect(await gateway.stub.testInternalProofValid({ ...input, proof: rich })).toBe(false);
    const legacy = await hmacHex(env.RELAY_INTERNAL_KEY, legacyInternalProofMessage(input));
    expect(await gateway.stub.testInternalProofValid({ ...input, proof: legacy })).toBe(false);
  });

  it.each(["base", "rich"] as const)("keeps the previous %s deadline absolute after actual eviction", async protocol => {
    const { gateway, input } = await proofTarget();
    const cutover = input.expiresAt - 30;
    const sign = protocol === "rich" ? signRichInternalProof : signInternalProof;
    const proof = await sign(input, { ...env, RELAY_INTERNAL_PROOF_KEYS: ring, RELAY_INTERNAL_PROOF_KEY_VERSION: "1" }, cutover);
    const config = { RELAY_INTERNAL_PROOF_KEYS: ring, RELAY_INTERNAL_PROOF_KEY_VERSION: "2",
      RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "2", RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: "1",
      RELAY_INTERNAL_PROOF_CUTOVER_AT: String(cutover) };
    const check = (now: number) => withConfiguration(gateway, config, async instance => {
      const clock = vi.spyOn(Date, "now").mockReturnValue(now * 1000);
      try {
        return protocol === "rich" ? await instance.testRichInternalProofValid({ ...input, proof })
          : await instance.testInternalProofValid({ ...input, proof });
      } finally { clock.mockRestore(); }
    });
    expect(await check(cutover)).toBe(true);
    await evictDurableObject(gateway.stub);
    expect(await check(cutover + 30)).toBe(true);
    expect(await check(cutover + 31)).toBe(false);
    // An old writer cannot sign past the configured overlap horizon.
    const later = { ...input, expiresAt: cutover + 31 };
    const laterProof = await sign(later, { ...env, RELAY_INTERNAL_PROOF_KEYS: ring, RELAY_INTERNAL_PROOF_KEY_VERSION: "1" }, cutover + 1);
    expect(await withConfiguration(gateway, config, async instance => protocol === "rich"
      ? instance.testRichInternalProofValid({ ...later, proof: laterProof })
      : instance.testInternalProofValid({ ...later, proof: laterProof }))).toBe(false);
  });

  it.each(["base", "rich"] as const)("accepts legacy %s HTTP exactly at its deadline and returns retryable after it", async protocol => {
    const { gateway, input } = await proofTarget();
    const cutover = input.expiresAt - 30;
    const rich = protocol === "rich";
    const proof = await hmacHex(env.RELAY_INTERNAL_KEY,
      rich ? legacyRichInternalProofMessage(input) : legacyInternalProofMessage(input));
    await withConfiguration(gateway, { RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "1",
      RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: "0", RELAY_INTERNAL_PROOF_CUTOVER_AT: String(cutover) }, async instance => {
      const clock = vi.spyOn(Date, "now").mockReturnValue(input.expiresAt * 1000);
      try {
        const accepted = await instance.fetch(request(input, proof, rich));
        expect(accepted.status).toBe(101);
        if (accepted.webSocket === null) throw new Error("synthetic_socket_missing");
        accepted.webSocket.accept();
        accepted.webSocket.close(1000);
        clock.mockReturnValue((input.expiresAt + 1) * 1000);
        const denied = await instance.fetch(request(input, proof, rich));
        expect(denied.status).toBe(503);
        expect(denied.webSocket).toBeNull();
        expect(denied.headers.get("retry-after")).toBe("1");
        expect(await denied.json()).toEqual({ error: "temporarily_unavailable" });
      } finally { clock.mockRestore(); }
    });
  });

  it("accepts legacy base and rich only under explicit fixed 1/0 overlap", async () => {
    const { gateway, input } = await proofTarget();
    const cutover = input.expiresAt - 30;
    const base = await hmacHex(env.RELAY_INTERNAL_KEY, legacyInternalProofMessage(input));
    const rich = await hmacHex(env.RELAY_INTERNAL_KEY, legacyRichInternalProofMessage(input));
    await withConfiguration(gateway, { RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "1",
      RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: "0", RELAY_INTERNAL_PROOF_CUTOVER_AT: String(cutover) }, async instance => {
      expect(await instance.testInternalProofValid({ ...input, proof: base })).toBe(true);
      expect(await instance.testRichInternalProofValid({ ...input, proof: rich })).toBe(true);
      expect(await instance.testRichInternalProofValid({ ...input, proof: base })).toBe(false);
      const clock = vi.spyOn(Date, "now").mockReturnValue((cutover + 31) * 1000);
      try { expect(await instance.testRichInternalProofValid({ ...input, proof: rich })).toBe(false); }
      finally { clock.mockRestore(); }
    });
  });

  it.each(["missing", "malformed"] as const)("rejects %s proof configuration before publishing a socket", async mode => {
    const { gateway, input } = await proofTarget();
    const proof = await signInternalProof(input, env);
    await withConfiguration(gateway, { RELAY_INTERNAL_PROOF_KEYS: mode === "missing" ? JSON.stringify({ 2: key2 }) : "not-json" }, async instance => {
      await expect(instance.testInternalProofValid({ ...input, proof })).rejects.toThrow("invalid_internal_key_ring");
      const response = await instance.fetch(request(input, proof, false));
      expect(response.status).toBe(503);
      expect(response.headers.get("retry-after")).toBe("1");
      expect(await response.json()).toEqual({error: "temporarily_unavailable"});
      expect(response.webSocket).toBeNull();
    });
    expect(await runInDurableObject(gateway.stub, (_instance, state) => state.getWebSockets("app").length)).toBe(0);
  });

  for (const rich of [false, true]) {
    it.each(["expiry", "legacy_cutoff", "cutover_during_crypto", "same_version_key_changed", "exact_deadline"] as const)(
      `rechecks live ${rich ? "rich" : "base"} proof eligibility after HMAC: %s`, async change => {
        const { gateway, input } = await proofTarget();
        const now = input.expiresAt - 30;
        const legacy = change === "legacy_cutoff";
        const config = { RELAY_INTERNAL_PROOF_KEYS: ring, RELAY_INTERNAL_PROOF_KEY_VERSION: "1",
          RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: legacy ? "1" : "",
          RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: legacy ? "0" : "",
          RELAY_INTERNAL_PROOF_CUTOVER_AT: legacy ? String(now) : "" };
        const proof = legacy
          ? await hmacHex(env.RELAY_INTERNAL_KEY, rich ? legacyRichInternalProofMessage(input) : legacyInternalProofMessage(input))
          : await (rich ? signRichInternalProof : signInternalProof)(input, { ...env, ...config }, now);
        await withConfiguration(gateway, config, async instance => {
          const bindings = Reflect.get(instance, "env") as InternalProofKeyEnvironment;
          let entered!: () => void, release!: () => void;
          const waiting = new Promise<void>(resolve => { entered = resolve; });
          const held = new Promise<void>(resolve => { release = resolve; });
          const original = crypto.subtle.sign.bind(crypto.subtle);
          const clock = vi.spyOn(Date, "now").mockReturnValue(now * 1000);
          const spy = vi.spyOn(crypto.subtle, "sign").mockImplementation(async (...args) => {
            const result = await original(...args); entered(); await held; return result;
          });
          try {
            // Exercise real publication for rejected proofs. The exact-boundary
            // control uses the same verifier RPC without creating a live socket.
            const pending = change === "exact_deadline"
              ? rich ? instance.testRichInternalProofValid({ ...input, proof })
                : instance.testInternalProofValid({ ...input, proof })
              : instance.fetch(request(input, proof, rich));
            void pending.catch(() => undefined);
            await waiting;
            if (change === "cutover_during_crypto") {
              bindings.RELAY_INTERNAL_PROOF_KEY_VERSION = "2";
              bindings.RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT = "2";
              bindings.RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION = "1";
              bindings.RELAY_INTERNAL_PROOF_CUTOVER_AT = String(now - 31);
            } else if (change === "same_version_key_changed") {
              bindings.RELAY_INTERNAL_PROOF_KEYS = JSON.stringify({ 1: key2, 2: key2 });
            } else {
              clock.mockReturnValue((now + (change === "exact_deadline" ? 30 : 31)) * 1000);
            }
            release();
            const result = await pending;
            if (change === "exact_deadline") expect(result).toBe(true);
            else {
              if (!(result instanceof Response)) throw new Error("expected_gateway_response");
              expect(result.status).toBe(503);
              expect(result.headers.get("retry-after")).toBe("1");
              expect(await result.json()).toEqual({error: "temporarily_unavailable"});
              expect(result.webSocket).toBeNull();
            }
          } finally { release(); spy.mockRestore(); clock.mockRestore(); }
        });
      });
  }

  for (const rich of [false, true]) {
    it.each(["pause", "device_delete", "gateway_delete"] as const)(`rechecks ${rich ? "rich" : "base"} lifecycle after held proof crypto during %s`, async action => {
      const { gateway, input } = await proofTarget();
      const proof = await (rich ? signRichInternalProof : signInternalProof)(input, env);
      await runInDurableObject(gateway.stub, async (instance, state) => {
        let entered!: () => void, release!: () => void;
        const waiting = new Promise<void>(resolve => { entered = resolve; });
        const held = new Promise<void>(resolve => { release = resolve; });
        let claimed = false;
        const original = crypto.subtle.sign.bind(crypto.subtle);
        const spy = vi.spyOn(crypto.subtle, "sign").mockImplementation(async (...args) => {
          const result = await original(...args);
          if (!claimed) { claimed = true; entered(); await held; }
          return result;
        });
        try {
          const pending = instance.fetch(request(input, proof, rich));
          void pending.catch(() => undefined);
          await waiting;
          if (action === "pause") {
            expect(instance.changeOperation({ identity: { kind: "gateway", ...gateway.access },
              operationId: crypto.randomUUID(), targetBindingHash: "a".repeat(64), planHash: "b".repeat(64),
              expectedRevision: 0, action: "pause" })).toMatchObject({ ok: true });
          } else if (action === "device_delete") {
            expect(await instance.deleteDevice({ ...gateway.access, deviceId: input.deviceId })).toBe(true);
          } else { expect(await instance.purge(gateway.access)).toBe(true); }
          release();
          if (action === "pause") await expect(pending).rejects.toThrow("operation_paused");
          else {
            const response = await pending;
            expect(response.status).toBe(404);
            expect(response.webSocket).toBeNull();
          }
          expect(state.getWebSockets("app")).toHaveLength(0);
        } finally { release(); spy.mockRestore(); }
      });
    });
  }
});
