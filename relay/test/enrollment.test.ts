// SPDX-License-Identifier: MIT
import { paidAccountGrant } from "./paid-cloud-fixture";
import {
  SELF,
  env,
  evictDurableObject,
  listDurableObjectIds,
  runInDurableObject,
} from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { createRelayWorker } from "../src";
import { deriveAssignedGatewayId, hmacHex, verifySelectedEnrollmentTokenEnvelope } from "../src/crypto";
import { ENROLLMENT_CLAIM_GRACE_MS, ENROLLMENT_TTL_SECONDS } from "../src/limits";
import { ACCOUNT_A } from "./helpers";

async function issueToken(
  expiresInSeconds = ENROLLMENT_TTL_SECONDS,
  accountId = crypto.randomUUID(),
) {
  const serviceGrant = paidAccountGrant(accountId);
  const account = env.RELAY_ACCOUNT.getByName(accountId);
  const id = env.ENROLLMENT_TOKEN.newUniqueId();
  const tokenGeneration = crypto.randomUUID();
  const reservation = await account.reserveEnrollment({
    serviceGrant,
    accountId,
    tokenDoId: id.toString(),
    tokenGeneration,
    expiresInSeconds,
    observedLifecycle: await account.getIssuanceLifecycle(accountId),
  });
  if (!reservation.ok) throw new Error(`reservation_failed_${reservation.code}`);
  const tokenStub = env.ENROLLMENT_TOKEN.get(id);
  const issued = await tokenStub.issue({
    serviceGrant,
    accountId: reservation.accountId,
    accountGeneration: reservation.accountGeneration,
    reservationId: reservation.reservationId,
    tokenDoId: reservation.tokenDoId,
    tokenGeneration: reservation.tokenGeneration,
    expiresInSeconds,
  });
  return { issued, tokenStub, accountId };
}

function enrollmentRequest(enrollmentToken: string, gatewayId: string) {
  return SELF.fetch("https://relay.test/relay/enroll", {
    method: "POST",
    headers: {
      authorization: "Bearer nous-oidc-access-token",
      "content-type": "application/json",
    },
    body: JSON.stringify({ enrollmentToken, gatewayId }),
  });
}

describe("stock Hermes enrollment", () => {
  it("keeps an unclaimed enrollment valid for fifteen minutes", async () => {
    expect(ENROLLMENT_TTL_SECONDS).toBe(900);
    const before = Date.now();
    const { issued, tokenStub } = await issueToken();
    const after = Date.now();
    expect(issued.expiresAt).toBeGreaterThanOrEqual(Math.floor(before / 1000) + 900);
    expect(issued.expiresAt).toBeLessThanOrEqual(Math.floor(after / 1000) + 900);
    expect(await runInDurableObject(tokenStub, (_instance, state) =>
      state.storage.sql.exec<{ expires_at: number }>("SELECT expires_at FROM enrollment_token").one().expires_at,
    )).toBeGreaterThanOrEqual(before + 900000);
  });

  it("serves an uncached public ambient token without a Nous identity", async () => {
    const response = await SELF.fetch("https://relay.test/relay/idp");
    expect(response.status).toBe(200);
    expect(response.headers.get("content-type")).toBe("text/plain; charset=utf-8");
    expect(response.headers.get("cache-control")).toBe("no-store");
    const bearer = await response.text();
    expect(bearer).toBe("unboundchat_relay_enrollment_needs_no_identity");
    expect(bearer).toMatch(/^[A-Za-z0-9_-]{32,}$/);
    const { issued, tokenStub } = await issueToken();
    const forwarded: string[] = [];
    const spy = await runInDurableObject(tokenStub, (instance) => {
      const prototype = Object.getPrototypeOf(instance) as typeof instance;
      const redeem = prototype.redeem;
      return vi.spyOn(prototype, "redeem").mockImplementation(function (this: typeof instance, input) {
        forwarded.push(JSON.stringify(input));
        return redeem.call(this, input);
      });
    });
    const log = vi.spyOn(console, "log");
    const warn = vi.spyOn(console, "warn");
    const error = vi.spyOn(console, "error");
    const info = vi.spyOn(console, "info");
    const debug = vi.spyOn(console, "debug");
    try {
      // Run ingress in this realm so the console spies cover the real handler;
      // the RPC spy covers everything crossing its storage boundary.
      const enrolled = await createRelayWorker().fetch(
        new Request("https://relay.test/relay/enroll", {
          method: "POST",
          headers: { authorization: `Bearer ${bearer}`, "content-type": "application/json" },
          body: JSON.stringify({ enrollmentToken: issued.enrollmentToken, gatewayId: "gw-no-nous" }),
        }),
        env,
      );
      expect(enrolled.status).toBe(200);
      expect(forwarded.length).toBeGreaterThan(0);
      expect(JSON.stringify(forwarded)).not.toContain(bearer);
      const stored = await runInDurableObject(tokenStub, (_instance, state) => {
        const tables = state.storage.sql.exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE '_cf_%'").toArray();
        return tables.map(({ name }) => state.storage.sql.exec(`SELECT * FROM "${name.replaceAll('"', '""')}"`).toArray());
      });
      expect(JSON.stringify(stored)).not.toContain(bearer);
      expect(JSON.stringify([log.mock.calls, warn.mock.calls, error.mock.calls, info.mock.calls, debug.mock.calls])).not.toContain(bearer);
    } finally {
      spy.mockRestore();
      log.mockRestore();
      warn.mockRestore();
      error.mockRestore();
      info.mockRestore();
      debug.mockRestore();
    }
  });

  it.each(["encrypt", "decrypt"] as const)("replays when a twin arrives while credential %s is pending", async (step) => {
    const { issued, tokenStub } = await issueToken();
    let entered!: () => void;
    let release!: () => void;
    const pending = new Promise<void>((resolve) => { entered = resolve; });
    const resume = new Promise<void>((resolve) => { release = resolve; });
    const crypt = crypto.subtle[step].bind(crypto.subtle);
    const spy = await runInDurableObject(tokenStub, () =>
      vi.spyOn(crypto.subtle, step).mockImplementationOnce(async (...args) => {
        const sealed = await crypt(...args);
        entered();
        await resume;
        return sealed;
      }),
    );
    let twinEntered!: () => void;
    const twinArrival = new Promise<void>((resolve) => { twinEntered = resolve; });
    const arrivalSpy = await runInDurableObject(tokenStub, (instance) => {
      const prototype = Object.getPrototypeOf(instance) as typeof instance;
      const redeem = prototype.redeem;
      let calls = 0;
      return vi.spyOn(prototype, "redeem").mockImplementation(function (this: typeof instance, input) {
        const result = redeem.call(this, input);
        if (this === instance && ++calls === 2) twinEntered();
        return result;
      });
    });
    const request = async () => {
      const response = await enrollmentRequest(issued.enrollmentToken, "gw-forced-race");
      return { status: response.status, body: await response.json() };
    };
    const first = request();
    let second: Awaited<ReturnType<typeof request>>;
    try {
      await pending;
      const twin = request();
      if (step === "decrypt") {
        // The first activation owns child setup. Let its queued twin arrive
        // before releasing it; the twin must then replay, not initialize again.
        await twinArrival;
        release();
      }
      second = await twin;
    } finally {
      release();
      spy.mockRestore();
      arrivalSpy.mockRestore();
    }
    const responses = [await first, second];
    expect(responses.map((response) => response.status)).toEqual([200, 200]);
    expect(responses[0]!.body).toEqual(responses[1]!.body);
  });

  it("issues one credential set and charges one allowance for ten concurrent twins", async () => {
    const { issued, tokenStub, accountId } = await issueToken();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const readAllowance = () => runInDurableObject(account, (_instance, state) =>
      state.storage.sql.exec<{ request_count: number }>(
        "SELECT request_count FROM rate_windows WHERE scope = 'enrollment_issue'",
      ).one().request_count,
    );
    expect(await readAllowance()).toBe(1);
    const responses = await Promise.all(Array.from({ length: 10 }, async () => {
      const response = await enrollmentRequest(issued.enrollmentToken, "gw-ten-twins");
      return { status: response.status, body: await response.json() };
    }));
    expect(responses.map((response) => response.status)).toEqual(Array(10).fill(200));
    for (const response of responses) expect(response.body).toEqual(responses[0]!.body);
    expect(await readAllowance()).toBe(1);
    expect(await account.inspect(accountId)).toMatchObject({ pending: 0, gateways: 1 });
    expect(await runInDurableObject(tokenStub, (_instance, state) =>
      state.storage.sql.exec(
        "SELECT state, credential_revision, claimed_gateway FROM enrollment_token",
      ).toArray(),
    )).toEqual([{ state: "CLAIMED", credential_revision: 1, claimed_gateway: 1 }]);
  });

  it("rejects a different assigned gateway for a consumed token", async () => {
    const { issued, tokenStub } = await issueToken();
    expect((await enrollmentRequest(issued.enrollmentToken, "gw-original")).status).toBe(200);
    const envelope = await verifySelectedEnrollmentTokenEnvelope(issued.enrollmentToken, env);
    if (envelope === null) throw new Error("test_token_envelope_missing");
    // HTTP derives the assigned route and deliberately ignores caller hostnames.
    // The token boundary must still refuse an actual different assigned route.
    expect(await tokenStub.redeem({
      secret: envelope.secret,
      gatewayId: "gw-different-assigned-route",
      envelope,
    })).toBeNull();
  });

  it("closes first-claim replay at the grace deadline and keeps expiry authoritative", async () => {
    const { issued, tokenStub, accountId } = await issueToken();
    const envelope = await verifySelectedEnrollmentTokenEnvelope(issued.enrollmentToken, env);
    if (envelope === null) throw new Error("test_token_envelope_missing");
    const response = await enrollmentRequest(issued.enrollmentToken, "gw-first");
    expect(response.status).toBe(200);
    const credentials = await response.json() as { gatewayId: string };
    const request = { secret: envelope.secret, envelope, gatewayId: credentials.gatewayId };
    await runInDurableObject(tokenStub, async (instance, state) => {
      const row = state.storage.sql.exec<{ claimed_at: number; expires_at: number }>(
        "SELECT claimed_at, expires_at FROM enrollment_token",
      ).one();
      expect(row.claimed_at).toBeTypeOf("number");
      const clock = vi.spyOn(Date, "now");
      const log = vi.spyOn(console, "log");
      try {
        clock.mockReturnValue(row.claimed_at + ENROLLMENT_CLAIM_GRACE_MS - 1);
        expect(await instance.redeem(request)).toEqual(credentials);
        expect(await instance.redeem({ ...request, gatewayId: "gw-other" })).toBeNull();
        clock.mockReturnValue(row.claimed_at + ENROLLMENT_CLAIM_GRACE_MS);
        await expect(instance.redeem(request)).rejects.toThrow("enrollment_code_used");
        expect(log).toHaveBeenCalledWith(JSON.stringify({ code: "enrollment.claim.refused", errorCode: "enrollment_code_used" }));
        expect(await instance.redeem({ ...request, gatewayId: "gw-other" })).toBeNull();
        clock.mockReturnValue(row.expires_at);
        expect(await instance.redeem(request)).toBeNull();
        expect(state.storage.sql.exec("SELECT claimed_at FROM enrollment_token").toArray()).toEqual([]);
      } finally {
        clock.mockRestore();
        log.mockRestore();
      }
    });
    const replacement = await issueToken(undefined, accountId);
    expect((await enrollmentRequest(replacement.issued.enrollmentToken, "gw-new-code")).status).toBe(200);
  });

  it("returns a distinct HTTP refusal for a used code", async () => {
    const { issued, tokenStub } = await issueToken();
    expect((await enrollmentRequest(issued.enrollmentToken, "gw-first")).status).toBe(200);
    await runInDurableObject(tokenStub, (_instance, state) => {
      state.storage.sql.exec("UPDATE enrollment_token SET claimed_at=?", Date.now() - ENROLLMENT_CLAIM_GRACE_MS);
    });
    await evictDurableObject(tokenStub);
    const response = await enrollmentRequest(issued.enrollmentToken, "gw-replay");
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "enrollment_code_used" });
    expect(response.headers.get("cache-control")).toBe("no-store");
  });

  it("uses the stored claim clock despite slow activation and a long-delayed first response", async () => {
    const { issued, tokenStub } = await issueToken();
    const envelope = await verifySelectedEnrollmentTokenEnvelope(issued.enrollmentToken, env);
    if (envelope === null) throw new Error("test_token_envelope_missing");
    const gatewayId = await deriveAssignedGatewayId(envelope.tokenDoId, envelope, env);
    const request = { secret: envelope.secret, envelope, gatewayId };
    await runInDurableObject(tokenStub, async (instance, state) => {
      const started = Date.now();
      const clock = vi.spyOn(Date, "now").mockReturnValue(started);
      const encrypt = crypto.subtle.encrypt.bind(crypto.subtle);
      const slowActivation = vi.spyOn(crypto.subtle, "encrypt").mockImplementationOnce(async (...args) => {
        const result = await encrypt(...args);
        clock.mockReturnValue(started + 60000);
        return result;
      });
      let ready!: () => void, deliver!: () => void;
      const persisted = new Promise<void>((resolve) => { ready = resolve; });
      const delivery = new Promise<void>((resolve) => { deliver = resolve; });
      let credentials: Awaited<ReturnType<typeof instance.redeem>>;
      const firstResponse = instance.redeem(request).then(async (result) => {
        credentials = result;
        ready();
        await delivery;
        return result;
      });
      try {
        await persisted;
        const claim = state.storage.sql.exec<{ claimed_at: number }>("SELECT claimed_at FROM enrollment_token").one();
        expect(claim.claimed_at).toBe(started + 60000);
        clock.mockReturnValue(claim.claimed_at + ENROLLMENT_CLAIM_GRACE_MS - 1000);
        expect(await instance.redeem(request)).toEqual(credentials!);
        clock.mockReturnValue(claim.claimed_at + ENROLLMENT_CLAIM_GRACE_MS + 1000);
        deliver();
        expect(await firstResponse).toEqual(credentials!);
        await expect(instance.redeem(request)).rejects.toThrow("enrollment_code_used");
        expect(state.storage.sql.exec("SELECT claimed_at FROM enrollment_token").one()).toEqual(claim);
      } finally {
        deliver();
        slowActivation.mockRestore();
        clock.mockRestore();
      }
    });
  });

  it("returns HTTP 403 when issued expiry and claim grace have both elapsed", async () => {
    const { issued, tokenStub } = await issueToken();
    expect((await enrollmentRequest(issued.enrollmentToken, "gw-first")).status).toBe(200);
    await runInDurableObject(tokenStub, (_instance, state) => {
      state.storage.sql.exec("UPDATE enrollment_token SET claimed_at=?, expires_at=?", Date.now() - ENROLLMENT_CLAIM_GRACE_MS - 1000, Date.now() - 1);
    });
    const response = await enrollmentRequest(issued.enrollmentToken, "gw-expired");
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "forbidden" });
  });

  it("closes legacy claims without inventing a new first-claim deadline", async () => {
    const { issued, tokenStub } = await issueToken();
    expect((await enrollmentRequest(issued.enrollmentToken, "gw-first")).status).toBe(200);
    await runInDurableObject(tokenStub, (_instance, state) => {
      state.storage.sql.exec("ALTER TABLE enrollment_token DROP COLUMN claimed_at");
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version=10");
    });
    await evictDurableObject(tokenStub);
    const response = await enrollmentRequest(issued.enrollmentToken, "gw-replay");
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "enrollment_code_used" });
  });

  it("treats the stock bearer as syntax only", async () => {
    const { issued } = await issueToken();
    const worker = createRelayWorker(async () => {
      throw new Error("stock_bearer_must_not_be_verified");
    });
    const response = await worker.fetch(
      new Request("https://relay.test/relay/enroll", {
        method: "POST",
        headers: {
          authorization: "Bearer nous-oidc-access-token",
          "content-type": "application/json",
        },
        body: JSON.stringify({
          enrollmentToken: issued.enrollmentToken,
          gatewayId: "gw-nous-bearer",
        }),
      }),
      env,
    );

    expect(response.status).toBe(200);
  });

  it("replays the exact credentials for the same request, including under a race", async () => {
    const { issued } = await issueToken();

    const gatewayId = "gw-stock-hermes-host";

    const [first, second] = await Promise.all([
      enrollmentRequest(issued.enrollmentToken, gatewayId),
      enrollmentRequest(issued.enrollmentToken, gatewayId),
    ]);
    expect([first.status, second.status]).toEqual([200, 200]);
    const firstBody = await first.json<{
      gatewayId: string;
      tenant: string;
      secret: string;
      deliveryKey: string;
    }>();
    const secondBody = await second.json();
    expect(secondBody).toEqual(firstBody);
    expect(firstBody).toMatchObject({
      gatewayId: expect.stringMatching(/^gw-[0-9a-f]{64}$/),
      tenant: expect.any(String),
      secret: expect.any(String),
      deliveryKey: expect.any(String),
    });
    expect(firstBody.gatewayId).not.toBe(gatewayId);
  });

  it("fails closed for bearer, body, ID, reuse, and gateway conflicts", async () => {
    const issue = async () => (await issueToken()).issued;
    const issued = await issue();

    const missingBearer = await SELF.fetch("https://relay.test/relay/enroll", {
      method: "POST",
      body: JSON.stringify({
        enrollmentToken: issued.enrollmentToken,
        gatewayId: "gw-host",
      }),
    });
    expect(missingBearer.status).toBe(401);

    const malformedBearer = await SELF.fetch(
      "https://relay.test/relay/enroll",
      {
        method: "POST",
        headers: {
          authorization: "Bearer  nous-oidc-access-token",
          "content-type": "application/json",
        },
        body: JSON.stringify({
          enrollmentToken: issued.enrollmentToken,
          gatewayId: "gw-malformed-bearer",
        }),
      },
    );
    expect(malformedBearer.status).toBe(401);

    const malformed = await SELF.fetch("https://relay.test/relay/enroll", {
      method: "POST",
      headers: {
        authorization: "Bearer caller-identity",
        "content-type": "application/json",
      },
      body: "{",
    });
    expect(malformed.status).toBe(400);

    const tooLarge = await SELF.fetch("https://relay.test/relay/enroll", {
      method: "POST",
      headers: {
        authorization: "Bearer caller-identity",
        "content-type": "application/json",
      },
      body: "x".repeat(16 * 1024 + 1),
    });
    expect(tooLarge.status).toBe(413);

    const chunkedBody = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new TextEncoder().encode("x".repeat(8 * 1024)));
        controller.enqueue(new TextEncoder().encode("x".repeat(8 * 1024 + 1)));
        controller.close();
      },
    });
    const chunkedTooLarge = await SELF.fetch(
      "https://relay.test/relay/enroll",
      {
        method: "POST",
        headers: {
          authorization: "Bearer caller-identity",
          "content-type": "application/json",
        },
        body: chunkedBody,
      },
    );
    expect(chunkedTooLarge.status).toBe(413);

    expect((await enrollmentRequest(issued.enrollmentToken, "bad id")).status).toBe(403);
    expect((await enrollmentRequest("bad-token", "gw-host")).status).toBe(403);
    const first = await enrollmentRequest(issued.enrollmentToken, "gw-first-host");
    expect(first.status).toBe(200);
    const firstBody = await first.json<{ gatewayId: string }>();
    const replay = await enrollmentRequest(issued.enrollmentToken, "gw-first-host");
    expect(replay.status).toBe(200);
    expect(await replay.json()).toEqual(firstBody);

    const conflicting = await issue();
    const independent = await enrollmentRequest(
      conflicting.enrollmentToken,
      "gw-first-host",
    );
    expect(independent.status).toBe(200);
    const independentBody = await independent.json<{ gatewayId: string }>();
    expect(independentBody.gatewayId).not.toBe(firstBody.gatewayId);
    const renamed = await enrollmentRequest(
      conflicting.enrollmentToken,
      "gw-recovered-host",
    );
    expect(renamed.status).toBe(200);
    expect(await renamed.json()).toEqual(independentBody);
  });

  it("prevents a deleted attacker hostname from squatting a later enrollment", async () => {
    const requestedGatewayId = "gw-predictable-victim-host";
    const attacker = await issueToken();
    const attackerResponse = await enrollmentRequest(
      attacker.issued.enrollmentToken,
      requestedGatewayId,
    );
    expect(attackerResponse.status).toBe(200);
    const attackerGateway = await attackerResponse.json<{ gatewayId: string }>();
    expect(attackerGateway.gatewayId).not.toBe(requestedGatewayId);
    const deleted = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${attackerGateway.gatewayId}`,
      {
        method: "DELETE",
        headers: {
          authorization: `Bearer test-account:${attacker.accountId}`,
        },
      },
    );
    expect(deleted.status).toBe(204);

    const legitimate = await issueToken();
    const legitimateResponse = await enrollmentRequest(
      legitimate.issued.enrollmentToken,
      requestedGatewayId,
    );
    expect(legitimateResponse.status).toBe(200);
    const legitimateGateway = await legitimateResponse.json<{
      gatewayId: string;
    }>();
    expect(legitimateGateway.gatewayId).not.toBe(attackerGateway.gatewayId);
    expect(
      await env.GATEWAY_DIRECTORY.getByName(legitimateGateway.gatewayId).lookup(
        legitimateGateway.gatewayId,
      ),
    ).toMatchObject({
      accountId: legitimate.accountId,
      gatewayId: legitimateGateway.gatewayId,
    });
  });

  it("rejects bad signed envelopes before allocating durable state", async () => {
    const { issued, tokenStub } = await issueToken();
    const [tokenId, secret] = issued.enrollmentToken.split(".");
    if (tokenId === undefined || secret === undefined) {
      throw new Error("test_token_shape_invalid");
    }
    const beforeTokens = (await listDurableObjectIds(env.ENROLLMENT_TOKEN))
      .map(String)
      .sort();
    const beforeDirectories = (await listDurableObjectIds(env.GATEWAY_DIRECTORY))
      .map(String)
      .sort();
    const beforeGateways = (await listDurableObjectIds(env.GATEWAY_RELAY))
      .map(String)
      .sort();
    const randomId = env.ENROLLMENT_TOKEN.newUniqueId().toString();
    const invalid = [
      `${tokenId}.${"A".repeat(43)}.${"0".repeat(64)}`,
      `${randomId}.${secret}.${"0".repeat(64)}`,
      `${tokenId}.${secret}.${"0".repeat(64)}`,
    ];
    for (const [index, value] of invalid.entries()) {
      expect(
        (await enrollmentRequest(value, `gw-invalid-envelope-${index}`)).status,
      ).toBe(403);
    }
    const wrongSecret = "B".repeat(43);
    const wrongSecretMac = await hmacHex(
      "fake-test-internal-key-that-is-at-least-32-bytes",
      `unbound-relay-enrollment-token:v1\0${tokenId}\0${wrongSecret}`,
    );
    expect(
      (
        await enrollmentRequest(
          `${tokenId}.${wrongSecret}.${wrongSecretMac}`,
          "gw-valid-envelope-wrong-secret",
        )
      ).status,
    ).toBe(403);
    expect(await tokenStub.inspect()).toMatchObject({ state: "ISSUED" });
    expect(
      (await listDurableObjectIds(env.ENROLLMENT_TOKEN)).map(String).sort(),
    ).toEqual(beforeTokens);
    expect(
      (await listDurableObjectIds(env.GATEWAY_DIRECTORY)).map(String).sort(),
    ).toEqual(beforeDirectories);
    expect(
      (await listDurableObjectIds(env.GATEWAY_RELAY)).map(String).sort(),
    ).toEqual(beforeGateways);
  });

  it("rejects an expired token", async () => {
    const { issued, accountId } = await issueToken(1);
    await new Promise((resolve) => setTimeout(resolve, 1_100));
    expect(
      (await enrollmentRequest(issued.enrollmentToken, "gw-expired-host")).status,
    ).toBe(403);
    expect(await env.RELAY_ACCOUNT.getByName(accountId).inspect(accountId)).toMatchObject({
      pending: 0,
    });
  });

  it("makes a gateway initialization replay idempotent", async () => {
    const gateway = env.GATEWAY_RELAY.getByName("gw-idempotent-initialization");
    const initialization = {
      accountId: ACCOUNT_A,
      accountGeneration: crypto.randomUUID(),
      gatewayId: "gw-idempotent-initialization",
      gatewayGeneration: crypto.randomUUID(),
      activationId: crypto.randomUUID(),
      secret: "gateway-secret-long-enough",
      deliveryKey: "delivery-key-long-enough",
      tenant: "tenant-id-long-enough",
      ownerId: "owner-id",
    };
    await expect(gateway.initializeEnrollment(initialization)).resolves.toBe(true);
    await expect(gateway.initializeEnrollment(initialization)).resolves.toBe(true);
    await expect(
      gateway.initializeEnrollment({
        ...initialization,
        secret: "different-secret",
      }),
    ).resolves.toBe(false);
  });

  it("uses the issued capability and ignores a second account JWT", async () => {
    const { issued } = await issueToken(ENROLLMENT_TTL_SECONDS, ACCOUNT_A);
    const stolen = await SELF.fetch("https://relay.test/relay/enroll", {
      method: "POST",
      headers: {
        authorization: "Bearer test-account-b",
        "content-type": "application/json",
      },
      body: JSON.stringify({
        enrollmentToken: issued.enrollmentToken,
        gatewayId: "gw-stolen-token",
      }),
    });
    expect(stolen.status).toBe(200);
    const credentials = await stolen.json();
    for (const requested of ["gw-stolen-token", "gw-owned-token"]) {
      const replay = await enrollmentRequest(issued.enrollmentToken, requested);
      expect(replay.status).toBe(200);
      expect(await replay.json()).toEqual(credentials);
    }
  });

  it("keeps the Worker surface narrow", async () => {
    expect((await SELF.fetch("https://relay.test/")).status).toBe(404);
    expect((await SELF.fetch("https://relay.test/admin")).status).toBe(404);
    expect((await SELF.fetch("https://relay.test/relay/enroll")).status).toBe(404);
  });
});
