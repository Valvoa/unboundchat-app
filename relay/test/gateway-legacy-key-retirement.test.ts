// SPDX-License-Identifier: MIT
import { env, runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { enrollGateway } from "./helpers";
import { createRelayWorker } from "../src/index";
import { openOperationalJson, type OperationalIdentity } from "../src/crypto";

const DELETION_TOKEN = "fake-test-relay-deletion-token";
const fid = "c123456789012345678901";
const key1 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const key2 = btoa(String.fromCharCode(...new Uint8Array(32).fill(1))).replace(
  /=+$/,
  "",
);

type Gateway = Awaited<ReturnType<typeof enrollGateway>>;
const identity = (g: Gateway) => ({ kind: "gateway" as const, ...g.access });

/** The internal routes share the deletion-failure bucket, which is derived from
 * the caller address. A distinct synthetic address per call keeps one test's
 * refusals from rate-limiting the next test's admissions. */
let operatorCalls = 0;
function operatorRequest(
  path: string,
  { token = DELETION_TOKEN }: { token?: string | null } = {},
): Request {
  operatorCalls++;
  const headers: Record<string, string> = {
    "cf-connecting-ip": `203.0.113.${operatorCalls % 250}`,
  };
  if (token !== null) headers.authorization = `Bearer ${token}`;
  return new Request(`https://relay.test${path}`, { method: "POST", headers });
}

function operatorFetch(
  path: string,
  options: { token?: string | null } = {},
): Promise<Response> {
  return SELF.fetch(operatorRequest(path, options));
}

/** Only the environment key under test moves; everything else stays the real
 * binding, so a refusal cannot be an accident of a hollow test environment. */
function overriddenEnv(overrides: Record<string, string | undefined>): Env {
  return new Proxy(env, {
    get(target, key, receiver) {
      return typeof key === "string" && key in overrides
        ? overrides[key]
        : Reflect.get(target, key, receiver);
    },
  });
}

function retirePath(gateway: Gateway): string {
  return `/internal/v1/accounts/${gateway.accountId}/gateways/${gateway.gatewayId}/retire-legacy-keys`;
}

/** Pinned v1 algorithm, kept independent of the current writer (which has no
 * legacy mode). A gateway enrolled before the operational ring existed carries
 * exactly these bytes under a format-1 tag. */
async function legacySeal(value: unknown, id: OperationalIdentity) {
  const e = new TextEncoder();
  const context = [
    id.purpose,
    id.accountId,
    id.accountGeneration,
    id.objectId,
    id.generation,
  ];
  const master = await crypto.subtle.importKey(
    "raw",
    e.encode(env.RELAY_INTERNAL_KEY),
    "HKDF",
    false,
    ["deriveKey"],
  );
  const key = await crypto.subtle.deriveKey({
    name: "HKDF",
    hash: "SHA-256",
    salt: await crypto.subtle.digest(
      "SHA-256",
      e.encode(JSON.stringify(["unbound-relay-operational-key:v1", ...context])),
    ),
    info: e.encode(`unbound-relay-operational:${id.purpose}:v1`),
  }, master, { name: "AES-GCM", length: 256 }, false, ["encrypt"]);
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const ciphertext = await crypto.subtle.encrypt({
    name: "AES-GCM",
    iv: nonce,
    additionalData: e.encode(
      JSON.stringify([
        "unbound-relay-operational-aad:v1",
        ...context,
        id.revision,
      ]),
    ),
    tagLength: 128,
  }, key, e.encode(JSON.stringify(value)));
  return { nonce: nonce.buffer, ciphertext };
}

interface CredentialRow extends Record<string, SqlStorageValue> {
  credential_nonce: ArrayBuffer;
  credential_ciphertext: ArrayBuffer;
  credential_format_version: 1 | 2;
  credential_key_version: number;
  credential_revision: number;
}

interface TokenRow extends Record<string, SqlStorageValue> {
  device_id: string;
  token_nonce: ArrayBuffer;
  token_ciphertext: ArrayBuffer;
  token_format_version: 1 | 2;
  token_key_version: number;
  token_revision: number;
}

function credentialRow(g: Gateway): Promise<CredentialRow> {
  return runInDurableObject(g.stub, (_instance, state) =>
    state.storage.sql.exec<CredentialRow>(
      `SELECT credential_nonce,credential_ciphertext,credential_format_version,
              credential_key_version,credential_revision
       FROM gateway_meta`,
    ).one());
}

function tokenRows(g: Gateway): Promise<TokenRow[]> {
  return runInDurableObject(g.stub, (_instance, state) =>
    state.storage.sql.exec<TokenRow>(
      `SELECT device_id,token_nonce,token_ciphertext,token_format_version,
              token_key_version,token_revision
       FROM device_push_registrations ORDER BY device_id`,
    ).toArray());
}

/** The gateway's own credentials, read through the current writer's tag before
 * anything is downgraded. `initializeEnrollment` compares against exactly these,
 * so it only answers true while the credential still opens. */
async function initialization(g: Gateway) {
  const row = await credentialRow(g);
  const activationId = await runInDurableObject(g.stub, (_instance, state) =>
    state.storage.sql.exec<{ activation_id: string }>(
      "SELECT activation_id FROM gateway_meta",
    ).one().activation_id);
  const credentials = await openOperationalJson<{
    secret: string;
    deliveryKey: string;
    tenant: string;
    ownerId: string;
  }>({
    formatVersion: row.credential_format_version,
    keyVersion: row.credential_key_version,
    nonce: row.credential_nonce,
    ciphertext: row.credential_ciphertext,
  }, {
    purpose: "active_gateway",
    accountId: g.accountId,
    accountGeneration: g.access.accountGeneration,
    objectId: g.gatewayId,
    generation: g.access.gatewayGeneration,
    revision: row.credential_revision,
  }, env);
  return { ...g.access, activationId, ...credentials };
}

async function registerPush(g: Gateway) {
  const deviceId = crypto.randomUUID();
  const device = await g.stub.registerDevice({ ...g.access, deviceId });
  await g.stub.registerPushToken({
    ...g.access,
    deviceId,
    provider: "fcm",
    token: fid,
  });
  return { deviceId, deviceGeneration: device.deviceGeneration };
}

/** Rewrites the stored rows as a pre-ring deployment wrote them: v1 bytes under
 * an explicit format-1 tag, same revisions, nothing else touched. */
async function downgradeToLegacy(g: Gateway, credentials: {
  secret: string;
  deliveryKey: string;
  tenant: string;
  ownerId: string;
}) {
  const credential = await credentialRow(g);
  const sealedCredential = await legacySeal({ secret: credentials.secret, deliveryKey: credentials.deliveryKey, tenant: credentials.tenant, ownerId: credentials.ownerId }, {
    purpose: "active_gateway",
    accountId: g.accountId,
    accountGeneration: g.access.accountGeneration,
    objectId: g.gatewayId,
    generation: g.access.gatewayGeneration,
    revision: credential.credential_revision,
  });
  const devices = await runInDurableObject(g.stub, (_instance, state) =>
    state.storage.sql.exec<{ device_id: string; device_generation: string; token_revision: number }>(
      `SELECT registration.device_id AS device_id,
              device.device_generation AS device_generation,
              registration.token_revision AS token_revision
       FROM device_push_registrations AS registration
       JOIN devices AS device ON device.device_id = registration.device_id`,
    ).toArray());
  const sealedTokens = await Promise.all(devices.map(async (device) => ({
    deviceId: device.device_id,
    sealed: await legacySeal({ provider: "fcm", token: fid }, {
      purpose: "device_push",
      accountId: g.accountId,
      accountGeneration: g.access.accountGeneration,
      objectId: `${g.gatewayId}:${device.device_id}`,
      generation: `${g.access.gatewayGeneration}:${device.device_generation}`,
      revision: device.token_revision,
    }),
  })));
  await runInDurableObject(g.stub, (_instance, state) => {
    state.storage.sql.exec(
      `UPDATE gateway_meta SET credential_nonce=?,credential_ciphertext=?,
         credential_format_version=1,credential_key_version=0`,
      sealedCredential.nonce,
      sealedCredential.ciphertext,
    );
    for (const token of sealedTokens) {
      state.storage.sql.exec(
        `UPDATE device_push_registrations
         SET token_nonce=?,token_ciphertext=?,token_format_version=1,token_key_version=0
         WHERE device_id=?`,
        token.sealed.nonce,
        token.sealed.ciphertext,
        token.deviceId,
      );
    }
  });
}

describe("gateway legacy operational key retirement", () => {
  it("retires legacy credential and push rows, and both still open afterwards", async () => {
    const g = await enrollGateway();
    const init = await initialization(g);
    const device = await registerPush(g);
    await downgradeToLegacy(g, init);
    const legacyRow = await credentialRow(g);
    expect(legacyRow.credential_format_version).toBe(1);

    expect(await g.stub.inspectOperationalKeyUsage(identity(g))).toMatchObject({
      state: "KNOWN",
      requiresLegacyInternalKey: true,
      keyPurposes: expect.arrayContaining([
        expect.objectContaining({ purpose: "active_gateway", formatVersion: 1, keyVersion: 0 }),
        expect.objectContaining({ purpose: "device_push", formatVersion: 1, keyVersion: 0 }),
      ]),
    });

    const result = await g.stub.retireLegacyOperationalKeys(identity(g));
    expect(Object.keys(result).sort()).toEqual([
      "credential", "identity", "pushTokens", "reason",
      "requiresLegacyInternalKey", "state", "writerKeyVersion",
    ]);
    expect(result).toEqual({
      identity: identity(g),
      state: "KNOWN",
      reason: null,
      writerKeyVersion: 1,
      credential: {
        before: { formatVersion: 1, keyVersion: 0 },
        after: { formatVersion: 2, keyVersion: 1 },
        resealed: true,
      },
      pushTokens: { resealed: 1, skipped: 0, current: 1, truncated: false },
      requiresLegacyInternalKey: false,
    });

    const credential = await credentialRow(g);
    expect(credential.credential_format_version).toBe(2);
    expect(credential.credential_key_version).toBe(1);
    // Retirement is a key change, not a credential rotation: the revision every
    // reader fences on must be exactly the one it was sealed under before.
    expect(credential.credential_revision).toBe(legacyRow.credential_revision);
    expect(await tokenRows(g)).toMatchObject([
      { token_format_version: 2, token_key_version: 1, token_revision: 1 },
    ]);

    // The credential must still be the credential: this answers true only when
    // the re-sealed value opens to exactly what was enrolled.
    expect(await g.stub.initializeEnrollment(init)).toBe(true);
    expect(
      await g.stub.testReadPushRegistration({ ...g.access, deviceId: device.deviceId }),
    ).toMatchObject({ provider: "fcm", token: fid });
    expect(await g.stub.inspectOperationalKeyUsage(identity(g))).toMatchObject({
      state: "KNOWN",
      requiresLegacyInternalKey: false,
      keyPurposes: expect.arrayContaining([
        expect.objectContaining({ purpose: "active_gateway", formatVersion: 2, keyVersion: 1 }),
        expect.objectContaining({ purpose: "device_push", formatVersion: 2, keyVersion: 1 }),
      ]),
    });
  });

  it("re-seals nothing on a second call and leaves the stored bytes alone", async () => {
    const g = await enrollGateway();
    const init = await initialization(g);
    await registerPush(g);
    await downgradeToLegacy(g, init);

    expect(await g.stub.retireLegacyOperationalKeys(identity(g))).toMatchObject({
      credential: { resealed: true },
      pushTokens: { resealed: 1 },
    });
    const credential = await credentialRow(g);
    const tokens = await tokenRows(g);

    expect(await g.stub.retireLegacyOperationalKeys(identity(g))).toEqual({
      identity: identity(g),
      state: "KNOWN",
      reason: null,
      writerKeyVersion: 1,
      credential: {
        before: { formatVersion: 2, keyVersion: 1 },
        after: { formatVersion: 2, keyVersion: 1 },
        resealed: false,
      },
      pushTokens: { resealed: 0, skipped: 0, current: 1, truncated: false },
      requiresLegacyInternalKey: false,
    });
    expect(await credentialRow(g)).toEqual(credential);
    expect(await tokenRows(g)).toEqual(tokens);
  });

  it("re-seals a stale ring version onto the current writer version", async () => {
    const g = await enrollGateway();
    const init = await initialization(g);
    const device = await registerPush(g);
    const before = await credentialRow(g);
    expect(before.credential_format_version).toBe(2);
    expect(before.credential_key_version).toBe(1);

    await runInDurableObject(g.stub, async (instance) => {
      const bindings = Reflect.get(instance, "env");
      const ring = bindings.RELAY_OPERATIONAL_KEYS;
      const active = bindings.RELAY_OPERATIONAL_KEY_VERSION;
      bindings.RELAY_OPERATIONAL_KEYS = JSON.stringify({ 1: key1, 2: key2 });
      bindings.RELAY_OPERATIONAL_KEY_VERSION = "2";
      try {
        expect(await instance.retireLegacyOperationalKeys(identity(g))).toEqual({
          identity: identity(g),
          state: "KNOWN",
          reason: null,
          writerKeyVersion: 2,
          credential: {
            before: { formatVersion: 2, keyVersion: 1 },
            after: { formatVersion: 2, keyVersion: 2 },
            resealed: true,
          },
          pushTokens: { resealed: 1, skipped: 0, current: 1, truncated: false },
          requiresLegacyInternalKey: false,
        });
        expect(await instance.initializeEnrollment(init)).toBe(true);
        expect(
          await instance.testReadPushRegistration({ ...g.access, deviceId: device.deviceId }),
        ).toMatchObject({ provider: "fcm", token: fid });
      } finally {
        bindings.RELAY_OPERATIONAL_KEYS = ring;
        bindings.RELAY_OPERATIONAL_KEY_VERSION = active;
      }
    });

    const after = await credentialRow(g);
    expect(after.credential_key_version).toBe(2);
    expect(after.credential_revision).toBe(before.credential_revision);
    expect(await tokenRows(g)).toMatchObject([
      { token_format_version: 2, token_key_version: 2 },
    ]);
  });

  it("answers the operator route only with the deletion token", async () => {
    const g = await enrollGateway();
    const init = await initialization(g);
    await registerPush(g);
    await downgradeToLegacy(g, init);

    expect(await operatorFetch(retirePath(g), { token: null }).then((r) => r.status))
      .toBe(401);
    const wrong = await operatorFetch(retirePath(g), { token: "not-the-token" });
    expect(wrong.status).toBe(401);
    expect(await credentialRow(g).then((row) => row.credential_format_version))
      .toBe(1);

    const response = await operatorFetch(retirePath(g));
    expect(response.status).toBe(200);
    const body = await response.json() as Record<string, unknown>;
    expect(Object.keys(body).sort()).toEqual([
      "credential", "identity", "pushTokens", "reason",
      "requiresLegacyInternalKey", "state", "writerKeyVersion",
    ]);
    expect(body).toMatchObject({
      state: "KNOWN",
      reason: null,
      writerKeyVersion: 1,
      credential: {
        before: { formatVersion: 1, keyVersion: 0 },
        after: { formatVersion: 2, keyVersion: 1 },
        resealed: true,
      },
      pushTokens: { resealed: 1, skipped: 0, current: 1, truncated: false },
      requiresLegacyInternalKey: false,
    });
    expect(body.identity).toEqual({ kind: "gateway", ...g.access });

    const absent = await operatorFetch(
      `/internal/v1/accounts/${g.accountId}/gateways/gw-stock-hermes-absent/retire-legacy-keys`,
    );
    expect(absent.status).toBe(404);
    expect(await absent.json()).toEqual({ error: "not_found" });

    const wrongMethod = await SELF.fetch(
      new Request(`https://relay.test${retirePath(g)}`, {
        method: "GET",
        headers: { authorization: `Bearer ${DELETION_TOKEN}` },
      }),
    );
    expect(wrongMethod.status).toBe(405);

    // On the real edge a POST always carries a body stream, empty or not.
    // An empty stream is the shape a plain operator POST arrives in and must be
    // admitted; a stream with bytes is still refused.
    const emptyStream = await SELF.fetch(
      new Request(`https://relay.test${retirePath(g)}`, {
        method: "POST",
        headers: { authorization: `Bearer ${DELETION_TOKEN}` },
        body: new ReadableStream<Uint8Array>({ start(controller) { controller.close(); } }),
      }),
    );
    expect(emptyStream.status).toBe(200);
    expect(((await emptyStream.json()) as { credential: { resealed: boolean } }).credential.resealed).toBe(false);
    const withBytes = await SELF.fetch(
      new Request(`https://relay.test${retirePath(g)}`, {
        method: "POST",
        headers: { authorization: `Bearer ${DELETION_TOKEN}` },
        body: new ReadableStream<Uint8Array>({
          start(controller) { controller.enqueue(new Uint8Array(0)); controller.enqueue(Uint8Array.of(1)); controller.close(); },
        }),
      }),
    );
    expect(withBytes.status).toBe(400);
    expect(await withBytes.json()).toEqual({ error: "invalid_request" });
  });

  it("fails closed when the lifecycle moves between opening and writing", async () => {
    const g = await enrollGateway();
    const init = await initialization(g);
    await registerPush(g);
    await downgradeToLegacy(g, init);
    const before = await credentialRow(g);

    await runInDurableObject(g.stub, async (instance, state) => {
      instance.testArmCryptoBarrier("credential");
      const pending = instance.retireLegacyOperationalKeys(identity(g));
      void pending.catch(() => undefined);
      await instance.testWaitForCryptoBarrier();
      state.storage.sql.exec(
        "UPDATE gateway_meta SET revision = revision + 1 WHERE singleton = 1",
      );
      instance.testReleaseCryptoBarrier();
      await expect(pending).rejects.toThrow("operational_decryption_failed");
    });

    // The row is untouched, so the retirement is simply still outstanding.
    expect(await credentialRow(g)).toEqual(before);
    expect(await g.stub.inspectOperationalKeyUsage(identity(g)))
      .toMatchObject({ requiresLegacyInternalKey: true });
    expect(await g.stub.retireLegacyOperationalKeys(identity(g))).toMatchObject({
      credential: { resealed: true },
      requiresLegacyInternalKey: false,
    });
  });

  it.each(["paused", "quarantine"] as const)(
    "never admits retirement while %s",
    async (mode) => {
      const g = await enrollGateway();
      const init = await initialization(g);
      await registerPush(g);
      await downgradeToLegacy(g, init);
      const before = await credentialRow(g);

      const worker = createRelayWorker();
      const response = await worker.fetch(
        operatorRequest(retirePath(g)),
        overriddenEnv({ RELAY_OPERATIONS_MODE: mode }),
      );
      expect(response.status).toBe(503);
      expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
      expect(await credentialRow(g)).toEqual(before);
    },
  );

  it("steps over a device revoked mid-pass and still reports a retirement", async () => {
    const g = await enrollGateway();
    const init = await initialization(g);
    const devices = [await registerPush(g), await registerPush(g)]
      .sort((left, right) => left.deviceId < right.deviceId ? -1 : 1);
    await downgradeToLegacy(g, init);
    // The pass walks registrations in device order, so revoking the later one
    // while the earlier one is held in crypto is exactly the race: it passed
    // the scan and is gone by the time its own row is opened.
    const [first, second] = devices;
    if (first === undefined || second === undefined) throw new Error("test_devices");

    const result = await runInDurableObject(g.stub, async (instance, state) => {
      instance.testArmCryptoBarrier("device_push");
      const pending = instance.retireLegacyOperationalKeys(identity(g));
      void pending.catch(() => undefined);
      await instance.testWaitForCryptoBarrier();
      state.storage.sql.exec(
        "UPDATE devices SET revoked_at = ? WHERE device_id = ?",
        Date.now(),
        second.deviceId,
      );
      instance.testReleaseCryptoBarrier();
      return pending;
    });

    expect(result).toMatchObject({
      state: "KNOWN",
      credential: { resealed: true },
      pushTokens: { resealed: 1, skipped: 1, current: 1, truncated: false },
      // The stepped-over row is still legacy, and says so.
      requiresLegacyInternalKey: true,
    });
    expect(
      await g.stub.testReadPushRegistration({ ...g.access, deviceId: first.deviceId }),
    ).toMatchObject({ provider: "fcm", token: fid });
    expect(await tokenRows(g)).toEqual(expect.arrayContaining([
      expect.objectContaining({ device_id: first.deviceId, token_format_version: 2 }),
      expect.objectContaining({ device_id: second.deviceId, token_format_version: 1 }),
    ]));
  });

  it("retires a PREPARED gateway's credential and leaves its push pass alone", async () => {
    const g = await enrollGateway();
    const init = await initialization(g);
    await registerPush(g);
    await downgradeToLegacy(g, init);
    await runInDurableObject(g.stub, (_instance, state) =>
      state.storage.sql.exec(
        "UPDATE gateway_meta SET state = 'PREPARED' WHERE singleton = 1",
      ).toArray());

    expect(await g.stub.retireLegacyOperationalKeys(identity(g))).toMatchObject({
      state: "KNOWN",
      reason: null,
      credential: {
        before: { formatVersion: 1, keyVersion: 0 },
        after: { formatVersion: 2, keyVersion: 1 },
        resealed: true,
      },
      // No device can register against a gateway that was never activated, so
      // the pass has nothing to do and does not pretend otherwise.
      pushTokens: { resealed: 0, skipped: 0, current: 0, truncated: false },
      requiresLegacyInternalKey: true,
    });
    expect(await credentialRow(g).then((row) => row.credential_format_version))
      .toBe(2);
  });

  it.each([
    ["schema_unsupported", (sql: SqlStorage) =>
      sql.exec("DELETE FROM _sql_schema_migrations WHERE version = 19")],
    ["gateway_not_active", (sql: SqlStorage) =>
      sql.exec("UPDATE gateway_meta SET state = 'TOMBSTONED' WHERE singleton = 1")],
  ] as const)("refuses with reason %s and touches nothing", async (reason, damage) => {
    const g = await enrollGateway();
    const init = await initialization(g);
    await registerPush(g);
    await downgradeToLegacy(g, init);
    const before = await credentialRow(g);

    const result = await runInDurableObject(g.stub, async (instance, state) => {
      damage(state.storage.sql).toArray();
      return instance.retireLegacyOperationalKeys(identity(g));
    });
    expect(result).toEqual({
      identity: identity(g),
      state: "UNKNOWN",
      reason,
      writerKeyVersion: null,
      credential: null,
      pushTokens: null,
      requiresLegacyInternalKey: null,
    });
    expect(await credentialRow(g)).toEqual(before);
  });

  it("refuses with reason writer_key_unusable rather than guessing a version", async () => {
    const g = await enrollGateway();
    const init = await initialization(g);
    await downgradeToLegacy(g, init);
    const before = await credentialRow(g);

    await runInDurableObject(g.stub, async (instance) => {
      const bindings = Reflect.get(instance, "env");
      const active = bindings.RELAY_OPERATIONAL_KEY_VERSION;
      bindings.RELAY_OPERATIONAL_KEY_VERSION = "0";
      try {
        expect(await instance.retireLegacyOperationalKeys(identity(g))).toMatchObject({
          state: "UNKNOWN",
          reason: "writer_key_unusable",
          credential: null,
          pushTokens: null,
          requiresLegacyInternalKey: null,
        });
      } finally {
        bindings.RELAY_OPERATIONAL_KEY_VERSION = active;
      }
    });
    expect(await credentialRow(g)).toEqual(before);
  });

  it("fails closed without the legacy key it would need to open a format-1 row", async () => {
    const g = await enrollGateway();
    const init = await initialization(g);
    await registerPush(g);
    await downgradeToLegacy(g, init);
    const before = await credentialRow(g);
    const tokens = await tokenRows(g);

    await runInDurableObject(g.stub, async (instance) => {
      const bindings = Reflect.get(instance, "env");
      const legacyKey = bindings.RELAY_INTERNAL_KEY;
      bindings.RELAY_INTERNAL_KEY = undefined;
      try {
        await expect(instance.retireLegacyOperationalKeys(identity(g)))
          .rejects.toThrow("invalid_relay_internal_key");
      } finally {
        bindings.RELAY_INTERNAL_KEY = legacyKey;
      }
    });

    expect(await credentialRow(g)).toEqual(before);
    expect(await tokenRows(g)).toEqual(tokens);
    expect(await g.stub.inspectOperationalKeyUsage(identity(g)))
      .toMatchObject({ requiresLegacyInternalKey: true });
  });
});
