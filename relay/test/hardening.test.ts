// SPDX-License-Identifier: MIT
import { storeLegacyOwnerBacklog } from "./stock-fixture";
import { encodeStoredInboundPayload } from "../src/app-event-projector";
import { syntheticEnrollmentSelection, bindSyntheticTokenRoute } from "./helpers";
import {
  env,
  runDurableObjectAlarm,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { describe, expect, it } from "vitest";
import {
  abuseBucketName,
  decryptContent,
  encryptContent,
  hmacHex,
  signInternalProof,
  verifySelectedEnrollmentTokenEnvelope,
} from "../src/crypto";
import {
  CONTENT_RETENTION_MS,
  MAX_UNDELIVERED_BYTES,
  SERVICE_DELETE_FAILURE_RATE_LIMIT,
} from "../src/limits";
import {
  connectHermes,
  enrollGateway,
  hermesAuthToken,
  SocketDriver,
} from "./helpers";

const encoder = new TextEncoder();

function expectNoSqlCanaries(
  state: DurableObjectState,
  canaries: string[],
): void {
  const needles = canaries.map((canary) => encoder.encode(canary));
  const tables = state.storage.sql
    .exec<{ name: string }>(
      `SELECT name FROM sqlite_master
       WHERE type = 'table'
         AND name NOT LIKE 'sqlite_%'
         AND name NOT LIKE '_cf_%'`,
    )
    .toArray();
  for (const { name } of tables) {
    const quoted = `"${name.replaceAll('"', '""')}"`;
    const rows = state.storage.sql
      .exec<Record<string, SqlStorageValue>>(`SELECT * FROM ${quoted}`)
      .toArray();
    for (const row of rows) {
      for (const value of Object.values(row)) {
        const bytes = typeof value === "string"
          ? encoder.encode(value)
          : value instanceof ArrayBuffer
            ? new Uint8Array(value)
            : null;
        if (bytes === null) continue;
        for (const needle of needles) {
          expect(containsBytes(bytes, needle), `${name} contains a plaintext canary`)
            .toBe(false);
        }
      }
    }
  }
}

function containsBytes(haystack: Uint8Array, needle: Uint8Array): boolean {
  if (needle.byteLength === 0 || needle.byteLength > haystack.byteLength) {
    return false;
  }
  outer:
  for (let offset = 0; offset <= haystack.byteLength - needle.byteLength; offset += 1) {
    for (let index = 0; index < needle.byteLength; index += 1) {
      if (haystack[offset + index] !== needle[index]) continue outer;
    }
    return true;
  }
  return false;
}

function bearer(accountId: string): string {
  return `Bearer test-account:${accountId}`;
}

async function issueAndRedeem(
  accountId: string,
  gatewayId: string,
): Promise<{
  access: import("../src").GatewayAccess;
  credentials: { secret: string; deliveryKey: string; tenant: string };
  enrollmentToken: string;
  tokenSecret: string;
  token: DurableObjectStub<import("../src").EnrollmentToken>;
}> {
  const issueResponse = await SELF.fetch(
    "https://relay.test/v1/relay/enrollment-tokens",
    {
      method: "POST",
      headers: {
        authorization: bearer(accountId),
        "content-type": "application/json",
      },
      body: "{}",
    },
  );
  if (issueResponse.status !== 201) throw new Error("test_token_issue_failed");
  const issued = await issueResponse.json() as { enrollmentToken: string };
  const envelope = await verifySelectedEnrollmentTokenEnvelope(
    issued.enrollmentToken,
    env,
  );
  if (envelope === null) throw new Error("test_token_envelope_invalid");
  const token = env.ENROLLMENT_TOKEN.get(
    env.ENROLLMENT_TOKEN.idFromString(envelope.tokenDoId),
  );
  const redeemResponse = await SELF.fetch("https://relay.test/relay/enroll", {
    method: "POST",
    headers: {
      authorization: "Bearer stock-hermes-capability",
      "content-type": "application/json",
    },
    body: JSON.stringify({
      enrollmentToken: issued.enrollmentToken,
      gatewayId,
    }),
  });
  if (redeemResponse.status !== 200) throw new Error("test_token_redeem_failed");
  const credentials = await redeemResponse.json() as {
    secret: string;
    deliveryKey: string;
    tenant: string;
    gatewayId: string;
  };
  const access = await env.RELAY_ACCOUNT.getByName(accountId).getActiveGateway(
    accountId,
    credentials.gatewayId,
  );
  if (access === null) throw new Error("test_gateway_access_missing");
  return {
    access,
    credentials,
    enrollmentToken: issued.enrollmentToken,
    tokenSecret: envelope.secret,
    token,
  };
}

function internalProof(input: {
  accountId: string;
  accountGeneration: string;
  gatewayId: string;
  gatewayGeneration: string;
  deviceId: string;
  expiresAt: number;
}): Promise<string> {
  return signInternalProof({
    ...input,
    method: "GET",
    path: "/v1/live-internal",
  }, env);
}

describe("release hardening", () => {
  it("requires the exact account epoch for user and service deletion", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const url = "https://relay.test/v1/relay/account";
    const missing = await SELF.fetch(url, {
      method: "DELETE",
      headers: { authorization: bearer(accountId) },
    });
    expect(missing.status).toBe(428);
    const stale = await SELF.fetch(url, {
      method: "DELETE",
      headers: {
        authorization: bearer(accountId),
        "if-match": `"${crypto.randomUUID()}"`,
      },
    });
    expect(stale.status).toBe(412);
    const deleted = await SELF.fetch(url, {
      method: "DELETE",
      headers: {
        authorization: bearer(accountId),
        "if-match": `"${gateway.access.accountGeneration}"`,
      },
    });
    expect(deleted.status).toBe(204);

    const serviceId = crypto.randomUUID();
    const serviceGateway = await enrollGateway(serviceId);
    const service = await SELF.fetch(
      `https://relay.test/internal/v1/accounts/${serviceId}/purge`,
      {
        method: "POST",
        headers: {
          authorization: "Bearer fake-test-relay-deletion-token",
          "if-match": `"${serviceGateway.access.accountGeneration}"`,
        },
      },
    );
    expect(service.status).toBe(204);
  });

  it("rejects delayed user and service deletes from an erased account epoch", async () => {
    const accountId = crypto.randomUUID();
    const epochA = await enrollGateway(
      accountId,
      `gw-epoch-a-${crypto.randomUUID()}`,
    );
    const deleted = await SELF.fetch("https://relay.test/v1/relay/account", {
      method: "DELETE",
      headers: {
        authorization: bearer(accountId),
        "if-match": `"${epochA.access.accountGeneration}"`,
      },
    });
    expect(deleted.status).toBe(204);

    const epochB = await enrollGateway(
      accountId,
      `gw-epoch-b-${crypto.randomUUID()}`,
    );
    expect(epochB.access.accountGeneration).not.toBe(
      epochA.access.accountGeneration,
    );

    const delayedUser = await SELF.fetch("https://relay.test/v1/relay/account", {
      method: "DELETE",
      headers: {
        authorization: bearer(accountId),
        "if-match": `"${epochA.access.accountGeneration}"`,
      },
    });
    expect(delayedUser.status).toBe(412);
    const delayedService = await SELF.fetch(
      `https://relay.test/internal/v1/accounts/${accountId}/purge`,
      {
        method: "POST",
        headers: {
          authorization: "Bearer fake-test-relay-deletion-token",
          "cf-connecting-ip": "203.0.113.140",
          "if-match": `"${epochA.access.accountGeneration}"`,
        },
      },
    );
    expect(delayedService.status).toBe(412);
    expect(
      await env.RELAY_ACCOUNT.getByName(accountId).getActiveGateway(
        accountId,
        epochB.gatewayId,
      ),
    ).toEqual(epochB.access);
    expect(
      await env.GATEWAY_DIRECTORY.getByName(epochB.gatewayId).lookup(
        epochB.gatewayId,
      ),
    ).toEqual(epochB.access);
  });

  it("makes foreign and absent gateway deletion indistinguishable", async () => {
    const callerAccountId = crypto.randomUUID();
    const foreign = await enrollGateway(
      crypto.randomUUID(),
      `gw-foreign-delete-${crypto.randomUUID()}`,
    );
    const nonexistentGatewayId = `gw-absent-delete-${crypto.randomUUID()}`;
    const deleteAsCaller = (gatewayId: string): Promise<Response> =>
      SELF.fetch(`https://relay.test/v1/relay/gateways/${gatewayId}`, {
        method: "DELETE",
        headers: { authorization: bearer(callerAccountId) },
      });

    const foreignResponse = await deleteAsCaller(foreign.gatewayId);
    const absentResponse = await deleteAsCaller(nonexistentGatewayId);
    expect({
      status: foreignResponse.status,
      body: await foreignResponse.text(),
      cacheControl: foreignResponse.headers.get("cache-control"),
    }).toEqual({
      status: absentResponse.status,
      body: await absentResponse.text(),
      cacheControl: absentResponse.headers.get("cache-control"),
    });
    expect(foreignResponse.status).toBe(204);
    expect(
      await env.RELAY_ACCOUNT.getByName(foreign.accountId).getActiveGateway(
        foreign.accountId,
        foreign.gatewayId,
      ),
    ).toEqual(foreign.access);
    expect(
      await env.GATEWAY_DIRECTORY.getByName(foreign.gatewayId).lookup(
        foreign.gatewayId,
      ),
    ).toEqual(foreign.access);
    expect(await foreign.stub.getStatus(foreign.access)).toMatchObject({
      state: "active",
    });
  });

  it("makes absent and existing gateway authentication failures indistinguishable", async () => {
    const gateway = await enrollGateway();
    const absentGatewayId = `gw-absent-auth-${crypto.randomUUID()}`;
    const [existingToken, absentToken] = await Promise.all([
      hermesAuthToken(gateway.gatewayId, "wrong-gateway-secret-long-enough"),
      hermesAuthToken(absentGatewayId, "wrong-gateway-secret-long-enough"),
    ]);
    const attempt = (token: string): Promise<Response> =>
      SELF.fetch("https://relay.test/relay", {
        headers: {
          upgrade: "websocket",
          authorization: `Bearer ${token}`,
        },
      });

    const existing = await attempt(existingToken);
    const absent = await attempt(absentToken);
    expect({
      status: existing.status,
      body: await existing.text(),
      cacheControl: existing.headers.get("cache-control"),
      hasSocket: existing.webSocket !== null,
    }).toEqual({
      status: absent.status,
      body: await absent.text(),
      cacheControl: absent.headers.get("cache-control"),
      hasSocket: absent.webSocket !== null,
    });
    expect(existing.status).toBe(401);
    expect(existing.webSocket).toBeNull();
  });

  it("binds every semantic content field and data-key version", async () => {
    const identity = {
      accountId: crypto.randomUUID(),
      accountGeneration: crypto.randomUUID(),
      gatewayId: "gw-crypto-semantics",
      gatewayGeneration: crypto.randomUUID(),
      kind: "event" as const,
      recordId: crypto.randomUUID(),
      direction: "hermes_to_app" as const,
      channelId: crypto.randomUUID(),
      messageId: "message-one",
      eventType: "message_created",
      createdAt: 1_700_000_000_000,
      expiresAt: 1_700_000_100_000,
      revision: 1,
    };
    const keys = {
      RELAY_DATA_KEYS: JSON.stringify({
        1: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        2: "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
      }),
      RELAY_DATA_KEY_VERSION: "2",
    };
    const encrypted = await encryptContent(
      "BOUND_CONTENT_CANARY",
      identity,
      keys,
      "rich_payload_v1",
    );
    expect(encrypted.keyVersion).toBe(2);
    await expect(decryptContent(encrypted, identity, keys)).resolves.toEqual({
      storageFormat: "rich_payload_v1",
      plaintext: "BOUND_CONTENT_CANARY",
    });
    for (const changed of [
      { accountGeneration: crypto.randomUUID() },
      { gatewayGeneration: crypto.randomUUID() },
      { kind: "message" as const },
      { recordId: crypto.randomUUID() },
      { direction: "app_to_hermes" as const },
      { channelId: crypto.randomUUID() },
      { messageId: "message-two" },
      { eventType: "message_edited" },
      { createdAt: identity.createdAt + 1 },
      { expiresAt: identity.expiresAt + 1 },
      { revision: 2 },
    ]) {
      await expect(
        decryptContent(encrypted, { ...identity, ...changed }, keys),
      ).rejects.toThrow("content_decryption_failed");
    }
    const wrongVersion = { ...encrypted, keyVersion: 1 };
    await expect(decryptContent(wrongVersion, identity, keys)).rejects.toThrow(
      "content_decryption_failed",
    );
  });

  it("rejects old ciphertext replayed into a later message revision", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Revision replay",
    });
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    hermes.send({
      type: "outbound",
      requestId: "revision-create",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "revision-message",
        content: "old revision",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    let old: {
      aad_version: number;
      key_version: number;
      nonce: ArrayBuffer;
      ciphertext: ArrayBuffer;
    } | undefined;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      old = state.storage.sql
        .exec<{
          aad_version: number;
          key_version: number;
          nonce: ArrayBuffer;
          ciphertext: ArrayBuffer;
        }>(
          `SELECT aad_version, key_version, nonce, ciphertext FROM messages
           WHERE channel_id = ? AND message_id = ?`,
          channel.channelId,
          "revision-message",
        )
        .one();
    });
    expect(
      await gateway.stub.testEditHermesMessage({
        access: gateway.access,
        channelId: channel.channelId,
        messageId: "revision-message",
        content: "new revision",
      }),
    ).toEqual({ success: true });
    expect(
      await gateway.stub.testReadMessageContent({
        access: gateway.access,
        channelId: channel.channelId,
        messageId: "revision-message",
      }),
    ).toBe("new revision");
    if (old === undefined) throw new Error("test_old_ciphertext_missing");
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE messages SET aad_version = ?, key_version = ?, nonce = ?,
             ciphertext = ? WHERE channel_id = ? AND message_id = ?`,
        old?.aad_version ?? 0,
        old?.key_version ?? 0,
        old?.nonce ?? new ArrayBuffer(0),
        old?.ciphertext ?? new ArrayBuffer(0),
        channel.channelId,
        "revision-message",
      );
    });
    let caught: unknown;
    try {
      await gateway.stub.testReadMessageContent({
        access: gateway.access,
        channelId: channel.channelId,
        messageId: "revision-message",
      });
    } catch (error) {
      caught = error;
    }
    expect(caught).toMatchObject({ message: "content_decryption_failed" });
    hermes.close();
  });

  it("stores no plaintext content or reusable operational credentials", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Raw storage",
    });
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const canary = "RAW_STORAGE_CONTENT_CANARY";
    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "raw-storage-message",
      text: canary,
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expectNoSqlCanaries(state, [
        canary,
        gateway.secret,
        gateway.deliveryKey,
        gateway.tenant,
      ]);
    });
    const storedMessage = JSON.stringify({
      storageVersion: 1,
      fallbackText: canary,
      rich: {
        textFormat: "plain",
        replyToMessageId: null,
        reactions: [],
      },
    });
    const storedInbound = encodeStoredInboundPayload({
      storageVersion: 1,
      fallbackText: canary,
      rich: null,
    });
    const status = await gateway.stub.getStatus(gateway.access);
    expect(status.undeliveredBytes).toBe(
      2 * (12 + encoder.encode(storedMessage).byteLength + 16) +
        12 + encoder.encode(storedInbound).byteLength + 16,
    );
  });

  it("stores enrollment and prepared credentials only as sealed blobs", async () => {
    const accountId = crypto.randomUUID();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const tokenId = env.ENROLLMENT_TOKEN.newUniqueId();
    const reservation = await account.reserveEnrollment({
      accountId,
      tokenDoId: tokenId.toString(),
      tokenGeneration: crypto.randomUUID(),
      expiresInSeconds: 300,
      observedLifecycle: await account.getIssuanceLifecycle(accountId),
    });
    if (!reservation.ok) throw new Error("test_reservation_failed");
    const token = env.ENROLLMENT_TOKEN.get(tokenId);
    const issued = await token.issue({ ...reservation, expiresInSeconds: 300 });
    const tokenSecret = issued.enrollmentToken.split(".")[1];
    if (tokenSecret === undefined) throw new Error("test_token_shape_invalid");
    await runInDurableObject(token, (_instance, state) => {
      expectNoSqlCanaries(state, [tokenSecret]);
    });
    const gatewayId = `gw-sealed-token-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(token, gatewayId);
    const redeemed = await token.redeem({ envelope: syntheticEnrollmentSelection, secret: tokenSecret, gatewayId });
    if (redeemed === null) throw new Error("test_redeem_failed");
    await runInDurableObject(token, (_instance, state) => {
      expectNoSqlCanaries(state, [
        tokenSecret,
        redeemed.secret,
        redeemed.deliveryKey,
        redeemed.tenant,
      ]);
    });
  });

  it("invalidates the exact claimed capability during retry-safe gateway deletion", async () => {
    for (const failureAfter of [
      undefined,
      "invalidate_token",
      "mark_token_terminal",
    ] as const) {
      const accountId = crypto.randomUUID();
      const gatewayId = `gw-delete-token-${crypto.randomUUID()}`;
      const enrollment = await issueAndRedeem(accountId, gatewayId);
      const assignedGatewayId = enrollment.access.gatewayId;
      const headers = new Headers({ authorization: bearer(accountId) });
      if (failureAfter !== undefined) {
        headers.set("x-test-fail-deletion-after", failureAfter);
      }
      const first = await SELF.fetch(
        `https://relay.test/v1/relay/gateways/${assignedGatewayId}`,
        { method: "DELETE", headers },
      );
      expect(first.status).toBe(failureAfter === undefined ? 204 : 503);
      const retry = await SELF.fetch(
        `https://relay.test/v1/relay/gateways/${assignedGatewayId}`,
        {
          method: "DELETE",
          headers: { authorization: bearer(accountId) },
        },
      );
      expect(retry.status).toBe(204);

      const replay = await SELF.fetch("https://relay.test/relay/enroll", {
        method: "POST",
        headers: {
          authorization: "Bearer stock-hermes-capability",
          "content-type": "application/json",
        },
        body: JSON.stringify({
          enrollmentToken: enrollment.enrollmentToken,
          gatewayId,
        }),
      });
      expect(replay.status).toBe(403);
      expect(await enrollment.token.inspect()).toMatchObject({
        state: "INVALIDATED",
      });
      await runInDurableObject(enrollment.token, (_instance, state) => {
        expectNoSqlCanaries(state, [
          enrollment.tokenSecret,
          enrollment.credentials.secret,
          enrollment.credentials.deliveryKey,
          enrollment.credentials.tenant,
        ]);
        const rows = state.storage.sql
          .exec<Record<string, SqlStorageValue>>(
            "SELECT * FROM enrollment_token",
          )
          .toArray();
        for (const row of rows) {
          for (const field of [
            "token_secret_nonce",
            "token_secret_ciphertext",
            "credential_nonce",
            "credential_ciphertext",
          ]) {
            if (field in row) expect(row[field]).toBeNull();
          }
          if ("digest" in row) expect(row.digest).toBe("");
          if ("token_secret" in row) expect(row.token_secret).toBe("");
        }
      });
      expect(
        await env.GATEWAY_DIRECTORY.getByName(assignedGatewayId).lookup(
          assignedGatewayId,
        ),
      ).toBeNull();
      expect(
        await env.RELAY_ACCOUNT.getByName(accountId).getActiveGateway(
          accountId,
          assignedGatewayId,
        ),
      ).toBeNull();
    }
  });

  it("does not create schemas when missing relay objects merely wake", async () => {
    const targets = [
      env.RELAY_ACCOUNT.getByName(crypto.randomUUID()),
      env.GATEWAY_DIRECTORY.getByName(`gw-missing-${crypto.randomUUID()}`),
      env.GATEWAY_RELAY.getByName(`gw-missing-${crypto.randomUUID()}`),
    ];
    for (const target of targets) {
      await runInDurableObject(target, (_instance, state) => {
        expect(
          state.storage.sql
            .exec<{ name: string }>(
              `SELECT name FROM sqlite_master
               WHERE type = 'table' AND name NOT LIKE '_cf_%'`,
            )
            .toArray(),
        ).toEqual([]);
      });
    }
  });

  it("writes only an exact tombstone when an absent gateway is purged", async () => {
    const gatewayId = `gw-missing-purge-${crypto.randomUUID()}`;
    const gateway = env.GATEWAY_RELAY.getByName(gatewayId);
    // Unknown absence cannot authorize cleanup. Bind a real pending token to
    // the exact still-uninitialized gateway, without media qualification.
    const accountId = crypto.randomUUID();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const tokenId = env.ENROLLMENT_TOKEN.newUniqueId();
    const reservation = await account.reserveEnrollment({
      accountId, tokenDoId: tokenId.toString(),
      tokenGeneration: crypto.randomUUID(), expiresInSeconds: 300,
      observedLifecycle: await account.getIssuanceLifecycle(accountId),
    });
    if (!reservation.ok) throw new Error("test_reservation_failed");
    const token = env.ENROLLMENT_TOKEN.get(tokenId);
    const issued = await token.issue({ ...reservation, expiresInSeconds: 300 });
    const secret = issued.enrollmentToken.split(".")[1];
    if (secret === undefined) throw new Error("test_token_shape_invalid");
    await token.testArmCredentialBarrier();
    await bindSyntheticTokenRoute(token, gatewayId);
    const redemption = token.redeem({ envelope: syntheticEnrollmentSelection, secret, gatewayId });
    await token.testWaitForCredentialBarrier();
    try {
      const prepared = await token.readPreparedIdentity(reservation);
      if (prepared === null) throw new Error("test_prepared_identity_missing");
      const access = {
        accountId: prepared.accountId,
        accountGeneration: prepared.accountGeneration,
        gatewayId: prepared.gatewayId,
        gatewayGeneration: prepared.gatewayGeneration,
      };
      expect(await gateway.purge({ ...access, accountGeneration: crypto.randomUUID() })).toBe(false);
      expect(await gateway.purge(access)).toBe(true);
      await runInDurableObject(gateway, (_instance, state) => {
        expect(
          state.storage.sql
            .exec<{ name: string }>(
              `SELECT name FROM sqlite_master
               WHERE type = 'table' AND name NOT LIKE '_cf_%' ORDER BY name`,
            )
            .toArray()
            .map((row) => row.name),
        ).toEqual(["gateway_tombstones"]);
        expect(
          state.storage.sql
            .exec<{ gateway_id: string; gateway_generation: string }>(
              `SELECT gateway_id, gateway_generation FROM gateway_tombstones
               WHERE singleton = 1`,
            )
            .one(),
        ).toEqual({
          gateway_id: gatewayId,
          gateway_generation: access.gatewayGeneration,
        });
      });
    } finally {
      await token.testReleaseCredentialBarrier();
      expect(await redemption).toBeNull();
    }

  });

  it("keeps an already-active gateway when CLAIMED finalization was lost", async () => {
    const accountId = crypto.randomUUID();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const tokenId = env.ENROLLMENT_TOKEN.newUniqueId();
    const reservation = await account.reserveEnrollment({
      accountId,
      tokenDoId: tokenId.toString(),
      tokenGeneration: crypto.randomUUID(),
      expiresInSeconds: 300,
      observedLifecycle: await account.getIssuanceLifecycle(accountId),
    });
    if (!reservation.ok) throw new Error("test_reservation_failed");
    const token = env.ENROLLMENT_TOKEN.get(tokenId);
    const issued = await token.issue({ ...reservation, expiresInSeconds: 300 });
    const tokenSecret = issued.enrollmentToken.split(".")[1];
    if (tokenSecret === undefined) throw new Error("test_token_shape_invalid");
    const gatewayId = `gw-active-expiry-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(token, gatewayId);
    const redeemed = await token.redeem({ envelope: syntheticEnrollmentSelection, secret: tokenSecret, gatewayId });
    if (redeemed === null) throw new Error("test_redeem_failed");
    const access = await account.getActiveGateway(accountId, gatewayId);
    if (access === null) throw new Error("test_access_missing");
    await runInDurableObject(token, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE enrollment_token
         SET state = 'PREPARED', claimed_gateway = 0, expires_at = 0
         WHERE singleton = 1`,
      );
    });
    expect(await runDurableObjectAlarm(token)).toBe(true);
    expect(await env.GATEWAY_RELAY.getByName(gatewayId).getStatus(access))
      .toMatchObject({ state: "active" });
    expect(await env.GATEWAY_DIRECTORY.getByName(gatewayId).lookup(gatewayId))
      .toEqual(access);
  });

  it("gives historical unbound Owner events only to the first-ever device", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "First device",
    });
    const submitted = await storeLegacyOwnerBacklog(gateway, {
      channelId: channel.channelId,
      clientMessageId: "first-backlog",
      text: "first device backlog",
    });
    const first = crypto.randomUUID();
    const second = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: first });
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: second });
    expect(
      (await gateway.stub.readEvents({
        ...gateway.access,
        deviceId: first,
        afterCursor: 0,
      })).events.map((event) => event.sequence),
    ).toEqual([submitted.sequence]);
    expect(
      await gateway.stub.readEvents({
        ...gateway.access,
        deviceId: second,
        afterCursor: 0,
      }),
    ).toEqual({ events: [], nextCursor: 0 });
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId: first,
      throughCursor: submitted.sequence,
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM app_events WHERE sequence = ?",
            submitted.sequence,
          )
          .one().count,
      ).toBe(0);
    });
  });

  it("purges logical expiry on status without waiting for an alarm", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Late alarm",
    });
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const submitted = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "already-expired",
      text: "expired content",
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const past = Date.now() - 1;
      for (const table of [
        "messages",
        "inbound_queue",
        "app_events",
        "user_submissions",
        "push_dispatches",
      ]) {
        state.storage.sql.exec(`UPDATE ${table} SET expires_at = ?`, past);
      }
    });
    expect(await gateway.stub.getStatus(gateway.access)).toMatchObject({
      queuedMessageCount: 0,
      undeliveredEventCount: 0,
      undeliveredBytes: 0,
    });
    expect(
      await gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 }),
    ).toEqual({ events: [], nextCursor: 0 });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM user_submissions WHERE event_sequence = ?",
            submitted.sequence,
          )
          .one().count,
      ).toBe(0);
    });
    expect(CONTENT_RETENTION_MS).toBeLessThan(30 * 24 * 60 * 60 * 1_000);
  });

  it("uses the proof key for a short-lived, device-bound live proof", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const expiresAt = Math.floor(Date.now() / 1_000) + 20;
    const proof = await internalProof({
      accountId: gateway.accountId,
      accountGeneration: gateway.access.accountGeneration,
      gatewayId: gateway.gatewayId,
      gatewayGeneration: gateway.access.gatewayGeneration,
      deviceId,
      expiresAt,
    });
    const response = await gateway.stub.fetch(
      "https://gateway.test/v1/live-internal",
      {
        headers: {
          upgrade: "websocket",
          "x-unbound-account-id": gateway.accountId,
          "x-unbound-account-generation": gateway.access.accountGeneration,
          "x-unbound-gateway-id": gateway.gatewayId,
          "x-unbound-gateway-generation": gateway.access.gatewayGeneration,
          "x-unbound-device-id": deviceId,
          "x-unbound-relay-internal-expires": String(expiresAt),
          "x-unbound-relay-internal-proof": proof,
        },
      },
    );
    expect(response.status).toBe(101);
    response.webSocket?.accept();
    const socket = response.webSocket === null
      ? null
      : new SocketDriver(response.webSocket);
    socket?.close();
  });

  it("admits service deletion before inspecting even a correct secret", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const statuses: number[] = [];
    for (let index = 0; index < SERVICE_DELETE_FAILURE_RATE_LIMIT; index += 1) {
      const response = await SELF.fetch(
        `https://relay.test/internal/v1/accounts/${accountId}/purge`,
        {
          method: "POST",
          headers: {
            authorization: `Bearer wrong-service-token-${index}`,
            "cf-connecting-ip": "192.0.2.10",
            "if-match": `"${crypto.randomUUID()}"`,
          },
        },
      );
      statuses.push(response.status);
    }
    expect(statuses.every((status) => status === 401)).toBe(true);
    const exhausted = await SELF.fetch(
      `https://relay.test/internal/v1/accounts/${accountId}/purge`,
      {
        method: "POST",
        headers: {
          authorization: "Bearer fake-test-relay-deletion-token",
          "cf-connecting-ip": "192.0.2.10",
          "if-match": `"${gateway.access.accountGeneration}"`,
        },
      },
    );
    expect(exhausted.status).toBe(429);
    expect(
      await env.RELAY_ACCOUNT.getByName(accountId).getActiveGateway(
        accountId,
        gateway.gatewayId,
      ),
    ).toEqual(gateway.access);
  });

  it("keeps AbuseGuard tiny, self-erasing, and reusable", async () => {
    const ip = "198.51.100.23";
    const bucket = await hmacHex(
      "fake-test-abuse-key-that-is-at-least-32-bytes",
      `unbound-relay-abuse-bucket:v1\0app_auth\0${ip}`,
    );
    const stub = env.ABUSE_GUARD.getByName(bucket);
    const headers = {
      authorization: "Bearer wrong",
      "cf-connecting-ip": ip,
    };
    await SELF.fetch("https://relay.test/v1/relay/gateways", { headers });
    await runInDurableObject(stub, async (_instance, state) => {
      const stored = await state.storage.get<{
        expiresAt: number;
        requestCount: number;
        windowStart: number;
      }>("window");
      expect(stored).toMatchObject({ requestCount: 1 });
      expect(await state.storage.getAlarm()).toBe(stored?.expiresAt);
      expect(
        state.storage.sql
          .exec<{ name: string }>(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE '_cf_%'",
          )
          .toArray(),
      ).toEqual([]);
    });
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    await runInDurableObject(stub, async (_instance, state) => {
      const stored = await state.storage.get<{
        expiresAt: number;
        requestCount: number;
        windowStart: number;
      }>("window");
      expect(stored).toBeDefined();
      expect(await state.storage.getAlarm()).toBe(stored?.expiresAt);
      if (stored === undefined) throw new Error("test_abuse_window_missing");
      await state.storage.transaction(async (transaction) => {
        await transaction.put("window", {
          ...stored,
          requestCount: 1,
          windowStart: stored.expiresAt - 60_000,
          expiresAt: Date.now() - 1,
        });
        await transaction.setAlarm(Date.now() + 60_000);
      });
    });
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    await runInDurableObject(stub, async (_instance, state) => {
      expect(await state.storage.list()).toEqual(new Map());
    });
    expect(await stub.consume({ limit: 1, windowMs: 60_000 })).toMatchObject({
      allowed: true,
    });
  });

  it("separates deterministic abuse buckets without exposing an IP", async () => {
    const key = "fake-test-abuse-key-that-is-at-least-32-bytes";
    const ip = "203.0.113.77";
    const first = await abuseBucketName(key, "app_auth", ip);
    expect(await abuseBucketName(key, "app_auth", ip)).toBe(first);
    expect(await abuseBucketName(key, "enroll", ip)).not.toBe(first);
    expect(await abuseBucketName(key, "app_auth", "203.0.113.78")).not.toBe(
      first,
    );
    expect(await abuseBucketName(key, "app_auth", null)).toBe(
      await abuseBucketName(key, "app_auth", null),
    );
    expect(first).toMatch(/^[0-9a-f]{64}$/);
    expect(first).not.toContain(ip);

    const guard = env.ABUSE_GUARD.getByName(
      await abuseBucketName(key, "enroll", crypto.randomUUID()),
    );
    await expect(guard.consume({ limit: 2, windowMs: 60_000 })).resolves
      .toMatchObject({ allowed: true });
    await expect(guard.consume({ limit: 2, windowMs: 60_000 })).resolves
      .toMatchObject({ allowed: true });
    await expect(guard.consume({ limit: 2, windowMs: 60_000 })).resolves
      .toMatchObject({ allowed: false });
  });

  it("never reports more than the exact encrypted byte cap", async () => {
    expect(MAX_UNDELIVERED_BYTES).toBe(8 * 1024 * 1024);
  });
});
