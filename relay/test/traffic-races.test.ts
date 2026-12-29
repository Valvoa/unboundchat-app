// SPDX-License-Identifier: MIT
import { setPaidCloudPlan } from "./cloud-grant-fixture";
import { connectStockFixtureHermes, withFixtureDrainCredentialBarrier } from "./stock-fixture";
import {MAX_CHANNEL_ACTIVE_BYTES} from "../src/retained-history";
import { syntheticEnrollmentSelection, bindSyntheticTokenRoute } from "./helpers";
import { env, runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { signInternalProof } from "../src/crypto";
import {
  AUTHENTICATED_HERMES_COSMETIC_FRAME_RATE_LIMIT,
  AUTHENTICATED_HERMES_FRAME_RATE_LIMIT,
  INTERNAL_PROOF_TTL_SECONDS,
  MAX_UNDELIVERED_BYTES,
} from "../src/limits";
import { MAX_FRAME_BYTES } from "../src/protocol";
import {
  connectHermes,
  enrollGateway,
  hermesAuthToken,
  type EnrolledGateway,
  SocketDriver,
} from "./helpers";

const testInternalKey = "fake-test-internal-key-that-is-at-least-32-bytes";

describe("bounded authenticated traffic", () => {
  it("counts a blank authenticated WebSocket frame before parsing", async () => {
    const gateway = await enrollGateway();
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    await runInDurableObject(gateway.stub, async (instance, state) => {
      // Await frame processing rather than guessing when a busy Worker runs it.
      await instance.webSocketMessage(state.getWebSockets("hermes")[0]!, "   \n");
      expect(
        state.storage.sql
          .exec<{ request_count: number }>(
            `SELECT request_count FROM rate_windows
             WHERE scope = 'authenticated_hermes_frames'`,
          )
          .one().request_count,
      ).toBe(1);
    });
    hermes.close();
  });

  it("counts malformed actions and closes at limit plus one", async () => {
    // This checks one rate window. Crossing a real minute boundary resets
    // the budget correctly and would leave this test waiting for a close.
    const clock = vi.spyOn(Date, "now").mockReturnValue(Date.now());
    try {
      const gateway = await enrollGateway();
      const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      await hermes.next();
      hermes.socket.send(
        `${Array.from(
          { length: AUTHENTICATED_HERMES_FRAME_RATE_LIMIT - 1 },
          () => "{}",
        ).join("\n")}\n`,
      );
      hermes.send({ type: "going_idle" });
      expect(await hermes.closed()).toMatchObject({
        code: 4429,
        reason: "rate_limited",
      });
    } finally { clock.mockRestore(); }
  });

  it("counts and rejects an oversized authenticated frame before parsing", async () => {
    const gateway = await enrollGateway();
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.socket.send("x".repeat(MAX_FRAME_BYTES + 1));
    expect(await hermes.closed()).toMatchObject({
      code: 1009,
      reason: "frame_too_large",
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ request_count: number }>(
            `SELECT request_count FROM rate_windows
             WHERE scope = 'authenticated_hermes_frames'`,
          )
          .one().request_count,
      ).toBe(1);
    });
  });

  it("keeps typing frames and real frames in separate rate windows", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Typing budget",
    });
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    const windowCount = (scope: string) =>
      runInDurableObject(gateway.stub, (_instance, state) =>
        state.storage.sql
          .exec<{ request_count: number }>(
            "SELECT request_count FROM rate_windows WHERE scope = ?",
            scope,
          )
          .toArray()[0]?.request_count ?? 0);
    const typing = (requestId: string) =>
      hermes.send({
        type: "outbound",
        requestId,
        action: { op: "typing", chat_id: channel.channelId },
      });

    // Typing never spends the real-frame budget.
    const realBefore = await windowCount("authenticated_hermes_frames");
    typing("typing-free");
    expect(await hermes.next()).toMatchObject({
      type: "outbound_result",
      requestId: "typing-free",
      result: { success: true },
    });
    expect(await windowCount("authenticated_hermes_frames")).toBe(realBefore);
    expect(await windowCount("authenticated_hermes_cosmetic_frames")).toBe(1);

    // An exhausted typing window drops typing only; real frames still flow.
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE rate_windows SET request_count = ?
         WHERE scope = 'authenticated_hermes_cosmetic_frames'`,
        AUTHENTICATED_HERMES_COSMETIC_FRAME_RATE_LIMIT,
      );
    });
    typing("typing-over");
    expect(await hermes.next()).toMatchObject({
      type: "outbound_result",
      requestId: "typing-over",
      result: { success: false },
    });
    hermes.send({ type: "going_idle" });
    expect(await hermes.next()).toMatchObject({ type: "going_idle_ack" });

    // An exhausted real window does not silence typing either.
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE rate_windows SET request_count = ?
         WHERE scope = 'authenticated_hermes_frames'`,
        AUTHENTICATED_HERMES_FRAME_RATE_LIMIT,
      );
      state.storage.sql.exec(
        `UPDATE rate_windows SET request_count = 0
         WHERE scope = 'authenticated_hermes_cosmetic_frames'`,
      );
    });
    typing("typing-real-exhausted");
    expect(await hermes.next()).toMatchObject({
      requestId: "typing-real-exhausted",
      result: { success: true },
    });
    hermes.send({ type: "going_idle" });
    expect(await hermes.closed()).toMatchObject({
      code: 4429,
      reason: "rate_limited",
    });
  });

  it("counts invalid UTF-8 as an authenticated frame", async () => {
    const gateway = await enrollGateway();
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.socket.send(new Uint8Array([0xff]).buffer);
    expect(await hermes.closed()).toMatchObject({
      code: 1007,
      reason: "invalid_frame",
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ request_count: number }>(
            `SELECT request_count FROM rate_windows
             WHERE scope = 'authenticated_hermes_frames'`,
          )
          .one().request_count,
      ).toBe(1);
    });
  });

  it("replaces Hermes without losing the ack-gated queue", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Reconnect",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const queued = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "reconnect-queue",
      text: "must replay",
    });
    const first = await connectStockFixtureHermes(gateway);
    first.send({ type: "hello", platform: "relay", botId: "" });
    await first.next();
    expect(await first.next()).toMatchObject({ bufferId: queued.bufferId });
    const closed = first.closed();
    const second = await connectStockFixtureHermes(gateway);
    expect(await closed).toMatchObject({ code: 1012, reason: "reconnected" });
    second.send({ type: "hello", platform: "relay", botId: "" });
    await second.next();
    expect(await second.next()).toMatchObject({ bufferId: queued.bufferId });
    second.close();
  });

  it("invalidates an in-flight frame from the replaced Hermes connection", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "In-flight replacement",
    });
    const first = await connectHermes(gateway.gatewayId, gateway.secret);
    first.send({ type: "hello", platform: "relay", botId: "" });
    await first.next();

    await gateway.stub.testArmCryptoBarrier("create");
    first.send({
      type: "outbound",
      requestId: "stale-in-flight-request",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "stale-in-flight-message",
        content: "must not persist",
      },
    });
    await gateway.stub.testWaitForCryptoBarrier();
    const replaced = first.closed();
    const second = await connectHermes(gateway.gatewayId, gateway.secret);
    expect(await replaced).toMatchObject({ code: 1012, reason: "reconnected" });
    await gateway.stub.testReleaseCryptoBarrier();
    await new Promise((resolve) => setTimeout(resolve, 10));

    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM messages WHERE message_id = ?",
            "stale-in-flight-message",
          )
          .one().count,
      ).toBe(0);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM outbound_requests WHERE request_id = ?",
            "stale-in-flight-request",
          )
          .one().count,
      ).toBe(0);
    });
    second.send({ type: "hello", platform: "relay", botId: "" });
    expect(await second.next()).toMatchObject({ type: "descriptor" });
    second.close();
  });

  it("keeps exactly one live app socket per device", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    await setPaidCloudPlan(gateway.stub);
    const sockets: SocketDriver[] = [];
    for (let index = 0; index < 10; index += 1) {
      const deviceId = crypto.randomUUID();
      await gateway.stub.registerDevice({ ...gateway.access, deviceId });
      const first = await openLive(accountId, gateway.gatewayId, deviceId);
      const replaced = first.closed();
      const second = await openLive(accountId, gateway.gatewayId, deviceId);
      expect(await replaced).toMatchObject({ code: 1012, reason: "reconnected" });
      sockets.push(second);
    }
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.getWebSockets("app")).toHaveLength(10);
      for (const socket of state.getWebSockets("app")) {
        expect(socket.deserializeAttachment()).toMatchObject({
          role: "app",
          accountId,
          accountGeneration: gateway.access.accountGeneration,
          gatewayId: gateway.gatewayId,
          gatewayGeneration: gateway.access.gatewayGeneration,
          deviceId: expect.any(String),
        });
      }
    });
    for (const socket of sockets) socket.close();
  });

  it("invalidates the old app connection before replacement close completes", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const first = await openLive(accountId, gateway.gatewayId, deviceId);

    await gateway.stub.testArmCryptoBarrier("socket_replace");
    const replacement = openLive(accountId, gateway.gatewayId, deviceId);
    await gateway.stub.testWaitForCryptoBarrier();
    first.socket.send("{}\n");
    expect(await first.closed()).toMatchObject({
      code: 4401,
      reason: "unauthorized",
    });
    await gateway.stub.testReleaseCryptoBarrier();
    const second = await replacement;
    second.close();
  });

  it("rejects a Hermes upgrade revoked while socket replacement is paused", async () => {
    const gateway = await enrollGateway();
    const first = await connectHermes(gateway.gatewayId, gateway.secret);
    const firstClosed = first.closed();
    const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);

    await gateway.stub.testArmCryptoBarrier("socket_replace");
    const replacement = SELF.fetch("https://relay.test/relay", {
      headers: {
        upgrade: "websocket",
        authorization: `Bearer ${token}`,
      },
    });
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.revoke(gateway.access);
    expect(await firstClosed).toMatchObject({
      code: 4401,
      reason: "unauthorized",
    });
    await gateway.stub.testReleaseCryptoBarrier();

    const rejected = await replacement;
    expect(rejected.status).toBe(401);
    expect(rejected.webSocket).toBeNull();
    expect(rejected.headers.get("cache-control")).toBe("no-store");
    expect(await rejected.json()).toEqual({ error: "unauthorized" });
  });

  it("rejects Hermes auth when its token expires during credential decrypt", async () => {
    const gateway = await enrollGateway();
    const expiresAt = Math.floor(Date.now() / 1_000) + 2;
    const token = await hermesAuthToken(
      gateway.gatewayId,
      gateway.secret,
      expiresAt,
    );

    await gateway.stub.testArmCryptoBarrier("credential");
    const pending = SELF.fetch("https://relay.test/relay", {
      headers: {
        upgrade: "websocket",
        authorization: `Bearer ${token}`,
      },
    });
    await gateway.stub.testWaitForCryptoBarrier();
    while (Math.floor(Date.now() / 1_000) < expiresAt) {
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
    await gateway.stub.testReleaseCryptoBarrier();

    const rejected = await pending;
    expect(rejected.status).toBe(401);
    expect(rejected.webSocket).toBeNull();
  });

  it("bounds and rejects every authenticated app inbound frame", async () => {
    for (const testCase of [
      { frame: "   \n", code: 1008, reason: "client_frames_unsupported" },
      { frame: "{", code: 1008, reason: "client_frames_unsupported" },
      {
        frame: "x".repeat(MAX_FRAME_BYTES + 1),
        code: 1009,
        reason: "frame_too_large",
      },
    ]) {
      const accountId = crypto.randomUUID();
      const gateway = await enrollGateway(accountId);
      const deviceId = crypto.randomUUID();
      await gateway.stub.registerDevice({ ...gateway.access, deviceId });
      const app = await openLive(accountId, gateway.gatewayId, deviceId);
      app.socket.send(testCase.frame);
      expect(await app.closed()).toMatchObject({
        code: testCase.code,
        reason: testCase.reason,
      });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(
          state.storage.sql
            .exec<{ request_count: number }>(
              `SELECT request_count FROM rate_windows
               WHERE scope = 'authenticated_app_frames'`,
            )
            .one().request_count,
        ).toBe(1);
      });
    }

    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const app = await openLive(accountId, gateway.gatewayId, deviceId);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const windowStart = Math.floor(Date.now() / 60_000) * 60_000;
      state.storage.sql.exec(
        `INSERT INTO rate_windows (scope, window_start, request_count)
         VALUES ('authenticated_app_frames', ?, ?)`,
        windowStart,
        AUTHENTICATED_HERMES_FRAME_RATE_LIMIT,
      );
    });
    app.socket.send("{}\n");
    expect(await app.closed()).toMatchObject({
      code: 4429,
      reason: "rate_limited",
    });
  }, 30_000);

  it("caps outbound retry rows before an action can create content", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Outbound cap",
    });
    await gateway.stub.testSetRetainedReceiptLimit(1000);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `WITH RECURSIVE numbers(value) AS (
           SELECT 1 UNION ALL SELECT value + 1 FROM numbers WHERE value < ?
         ) INSERT INTO outbound_requests
           (request_id, channel_id, fingerprint_hash, result_json, expires_at)
         SELECT 'seed-' || value, NULL, hex(randomblob(32)),
                '{"success":false}', ? FROM numbers`,
        1000 - 1,
        Date.now() + 60_000,
      );
    });
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    hermes.send({
      type: "outbound",
      requestId: "at-boundary",
      action: { op: "get_chat_info", chat_id: channel.channelId },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    hermes.send({
      type: "outbound",
      requestId: "over-boundary",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: "stored only after room frees",
      },
    });
    expect(await hermes.next()).toMatchObject({requestId:"over-boundary",result:{success:false,code:"capacity_unavailable",effect:"not_applied",retryable:true}});
    hermes.close();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM outbound_requests",
          )
          .one().count,
      ).toBe(1000);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM app_events",
          )
          .one().count,
      ).toBe(0);
      state.storage.sql.exec(
        "DELETE FROM outbound_requests WHERE request_id = 'seed-1'",
      );
    });
    const retry = await connectHermes(gateway.gatewayId, gateway.secret);
    retry.send({ type: "hello", platform: "relay", botId: "" });
    await retry.next();
    retry.send({
      type: "outbound",
      requestId: "over-boundary",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: "stored only after room frees",
      },
    });
    expect(await retry.next()).toMatchObject({
      requestId: "over-boundary",
      result: { success: true, message_id: "over-boundary" },
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM outbound_requests
             WHERE request_id = 'over-boundary'`,
          )
          .one().count,
      ).toBe(1);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM app_events WHERE message_id = ?",
            "over-boundary",
          )
          .one().count,
      ).toBe(1);
    });
    const independent = await enrollGateway();
    const otherChannel = await independent.stub.createChannel({
      ...independent.access,
      displayName: "Independent",
    });
    const otherHermes = await connectHermes(independent.gatewayId, independent.secret);
    otherHermes.send({ type: "hello", platform: "relay", botId: "" });
    await otherHermes.next();
    otherHermes.send({
      type: "outbound",
      requestId: "independent-action",
      action: { op: "get_chat_info", chat_id: otherChannel.channelId },
    });
    expect(await otherHermes.next()).toMatchObject({ result: { success: true } });
    hermes.close();
    retry.close();
    otherHermes.close();
  }, 30_000);

  it("rejects every mutated or out-of-window internal live proof", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const otherDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: otherDeviceId });
    const base: InternalLiveInput = {
      accountId: gateway.accountId,
      accountGeneration: gateway.access.accountGeneration,
      gatewayId: gateway.gatewayId,
      gatewayGeneration: gateway.access.gatewayGeneration,
      deviceId,
      method: "GET",
      path: "/v1/live-internal",
      expiresAt: Math.floor(Date.now() / 1_000) + INTERNAL_PROOF_TTL_SECONDS,
    };
    const valid = await directLive(gateway, base, base, testInternalKey);
    expect(valid.status).toBe(101);
    valid.webSocket?.accept();
    valid.webSocket?.close(1000, "test_done");

    const mutationCases: Array<{ name: string; input: InternalLiveInput; status: 404 | 503 }> = [
      { name: "account identity", input: { ...base, accountId: crypto.randomUUID() }, status: 404 },
      { name: "account generation", input: { ...base, accountGeneration: crypto.randomUUID() }, status: 404 },
      { name: "gateway identity", input: { ...base, gatewayId: `gw-mutated-${crypto.randomUUID()}` }, status: 404 },
      { name: "gateway generation", input: { ...base, gatewayGeneration: crypto.randomUUID() }, status: 404 },
      // This device exists: rejection is the proof's authenticated tuple mismatch.
      { name: "proof device binding", input: { ...base, deviceId: otherDeviceId }, status: 503 },
      { name: "missing route", input: { ...base, path: "/v1/not-live-internal" }, status: 404 },
      { name: "malformed expiry header", input: { ...base, expiresAt: Number.NaN }, status: 404 },
    ];
    const assertRetryable = async (response: Response) => {
      expect(response.status).toBe(503);
      expect(response.headers.get("retry-after")).toBe("1");
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(response.webSocket).toBeNull();
      expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
    };
    for (const { name, input, status } of mutationCases) {
      const response = await directLive(gateway, input, base, testInternalKey);
      expect(response.status, name).toBe(status);
      expect(response.webSocket, name).toBeNull();
      if (status === 503) await assertRetryable(response);
    }
    const baseProof = await signInternalProof(base, env);
    expect(
      await gateway.stub.testInternalProofValid({
        ...base,
        method: "POST",
        proof: baseProof,
      }),
    ).toBe(false);

    const expired = { ...base, expiresAt: Math.floor(Date.now() / 1_000) - 1 };
    await assertRetryable(await directLive(gateway, expired, expired, testInternalKey));
    // The exact one-second boundary is pinned with a fixed clock in
    // internal-proof-key-rotation.test.ts. Here the relay reads the wall
    // clock, which can tick between signing and checking on a loaded runner,
    // so the excessive expiry sits well past the window.
    const excessive = {
      ...base,
      expiresAt: Math.floor(Date.now() / 1_000) + INTERNAL_PROOF_TTL_SECONDS + 60,
    };
    await assertRetryable(await directLive(gateway, excessive, excessive, testInternalKey));
    await assertRetryable(await directLive(
      gateway,
      base,
      base,
      "wrong-test-internal-key-that-is-at-least-32-bytes",
    ));
  });

  it("cannot report idempotent initialization after credential decrypt races purge", async () => {
    const gatewayId = `gw-init-race-${crypto.randomUUID()}`;
    const gateway = env.GATEWAY_RELAY.getByName(gatewayId);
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
    const secret = issued.enrollmentToken.split(".")[1];
    if (secret === undefined) throw new Error("test_token_shape_invalid");
    await token.testArmCredentialBarrier();
    await bindSyntheticTokenRoute(token, gatewayId);
    const redemption = token.redeem({ envelope: syntheticEnrollmentSelection, secret, gatewayId });
    await token.testWaitForCredentialBarrier();
    try {
      const prepared = await token.readPreparedIdentity(reservation);
      if (prepared === null) throw new Error("test_prepared_identity_missing");
      const initialization = {
        accountId: prepared.accountId,
        accountGeneration: prepared.accountGeneration,
        gatewayId: prepared.gatewayId,
        gatewayGeneration: prepared.gatewayGeneration,
        activationId: prepared.activationId,
        secret: "known-gateway-secret-long-enough",
        deliveryKey: "known-delivery-key-long-enough",
        tenant: "known-tenant-long-enough",
        ownerId: accountId,
      };
      expect(await gateway.initializeEnrollment(initialization)).toBe(true);
      await gateway.testArmCryptoBarrier("credential");
      const pending = Promise.resolve(gateway.initializeEnrollment(initialization));
      void pending.catch(() => undefined);
      await gateway.testWaitForCryptoBarrier();
      try {
        expect(await gateway.purge({
          accountId: initialization.accountId,
          accountGeneration: initialization.accountGeneration,
          gatewayId,
          gatewayGeneration: initialization.gatewayGeneration,
        })).toBe(true);
      } finally {
        await gateway.testReleaseCryptoBarrier();
      }
      await expectRpcFailure(pending, "operational_decryption_failed");
    } finally {
      await token.testReleaseCredentialBarrier();
      expect(await redemption).toBeNull();
    }
  });

  it("does not drain a queued message after its channel is archived", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Archive during drain",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "archive-during-drain",
      text: "must stay queued",
    });
    const hermes = await connectStockFixtureHermes(gateway);
    await withFixtureDrainCredentialBarrier(gateway, async () => {
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      expect(await hermes.next()).toMatchObject({ type: "descriptor" });
      await gateway.stub.testWaitForCryptoBarrier();
      expect(
        await gateway.stub.patchChannel({
          ...gateway.access,
          channelId: channel.channelId,
          archived: true,
        }),
      ).toMatchObject({ archived: true });
      await gateway.stub.testReleaseCryptoBarrier();
      await expect(hermes.next(50)).rejects.toThrow("websocket_frame_timeout");
      expect((await gateway.stub.getStatus(gateway.access)).queuedMessageCount).toBe(1);
    });
    hermes.close();
  });

  it("honors going-idle while a queued message waits on credential decrypt", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Idle during drain",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "idle-during-drain",
      text: "must wait for reconnect",
    });
    const hermes = await connectStockFixtureHermes(gateway);
    await withFixtureDrainCredentialBarrier(gateway, async () => {
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      expect(await hermes.next()).toMatchObject({ type: "descriptor" });
      await gateway.stub.testWaitForCryptoBarrier();
      hermes.send({ type: "going_idle" });
      expect(await hermes.next()).toMatchObject({ type: "going_idle_ack" });
      await gateway.stub.testReleaseCryptoBarrier();
      await expect(hermes.next(50)).rejects.toThrow("websocket_frame_timeout");
      expect((await gateway.stub.getStatus(gateway.access)).queuedMessageCount).toBe(1);
    });
    hermes.close();
  });
});

describe("generation-fenced v2 event pages", () => {
  it("recomputes an event page when ACK wins during the final barrier", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const deviceGeneration = await registerV2(gateway, deviceId);
    await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId: crypto.randomUUID(),
    });
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "V2 ACK race",
    });
    const event = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "v2-ack-race",
      text: "do not return after ACK",
    });
    await gateway.stub.testArmCryptoBarrier("read_page");
    const pending = readV2(gateway, deviceId, deviceGeneration);
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId,
      throughCursor: event.sequence,
    });
    await gateway.stub.testReleaseCryptoBarrier();

    expect(await (await pending).json()).toMatchObject({
      kind: "gap",
      events: [],
      gap: { fromExclusive: 0, throughCursor: event.sequence },
      nextCursor: event.sequence,
    });
  });

  it("rejects an old generation after the same UUID is revoked and renewed", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const deviceGeneration = await registerV2(gateway, deviceId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "V2 generation race",
    });

    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "v2-generation-race",
      text: "old generation must fail",
    });
    await gateway.stub.testArmCryptoBarrier("read_page");
    const pending = readV2(gateway, deviceId, deviceGeneration);
    await gateway.stub.testWaitForCryptoBarrier();
    expect(await gateway.stub.deleteDevice({ ...gateway.access, deviceId })).toBe(
      true,
    );
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await gateway.stub.testReleaseCryptoBarrier();

    const response = await pending;
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({
      error: "device_generation_mismatch",
    });
  });

  it("never returns a stale gap after the gateway is purged", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const deviceGeneration = await registerV2(gateway, deviceId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "V2 purge race",
    });

    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "v2-purge-gap",
      text: "removed before read",
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec("DELETE FROM push_dispatches");
      state.storage.sql.exec("DELETE FROM push_deliveries");
      state.storage.sql.exec("DELETE FROM event_recipients");
      state.storage.sql.exec("DELETE FROM app_events");
    });
    await gateway.stub.testArmCryptoBarrier("read_page");
    const pending = readV2(gateway, deviceId, deviceGeneration);
    await gateway.stub.testWaitForCryptoBarrier();
    expect(await gateway.stub.purge(gateway.access)).toBe(true);
    await gateway.stub.testReleaseCryptoBarrier();

    expect((await pending).status).toBe(404);
  });

  it("turns a channel deletion during decryption into a gap", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const deviceGeneration = await registerV2(gateway, deviceId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "V2 channel race",
    });
    const event = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "v2-channel-race",
      text: "deleted during read",
    });
    await gateway.stub.testArmCryptoBarrier("read_page");
    const pending = readV2(gateway, deviceId, deviceGeneration);
    await gateway.stub.testWaitForCryptoBarrier();
    expect(await gateway.stub.deleteChannel({
      ...gateway.access,
      channelId: channel.channelId,
    })).toBe(true);
    await gateway.stub.testReleaseCryptoBarrier();

    expect(await (await pending).json()).toMatchObject({
      kind: "gap",
      gap: { fromExclusive: 0, throughCursor: event.sequence },
    });
  });

  it("lets a harmless renewal pass but rejects changed event metadata", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const deviceGeneration = await registerV2(gateway, deviceId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "V2 metadata race",
    });
    const event = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "v2-metadata-race",
      text: "stable content",
    });
    await gateway.stub.testArmCryptoBarrier("read_page");
    const renewedRead = readV2(gateway, deviceId, deviceGeneration);
    await gateway.stub.testWaitForCryptoBarrier();
    const renewed = await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId,
    });
    expect(renewed.deviceGeneration).toBe(deviceGeneration);
    await gateway.stub.testReleaseCryptoBarrier();
    expect(await (await renewedRead).json()).toMatchObject({
      kind: "events",
      events: [{ sequence: event.sequence }],
    });

    await gateway.stub.testArmCryptoBarrier("read_page");
    const changedRead = readV2(gateway, deviceId, deviceGeneration);
    await gateway.stub.testWaitForCryptoBarrier();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE app_events SET created_at = created_at + 1 WHERE sequence = ?",
        event.sequence,
      );
    });
    await gateway.stub.testReleaseCryptoBarrier();
    const changed = await changedRead;
    expect(changed.status).toBe(503);
    expect(await changed.json()).toEqual({ error: "retained_content_unavailable" });
  });

  it("keeps an append beyond the captured high watermark for the next page", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const deviceGeneration = await registerV2(gateway, deviceId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "V2 append race",
    });

    await gateway.stub.testArmCryptoBarrier("read_page");
    const pending = readV2(gateway, deviceId, deviceGeneration);
    await gateway.stub.testWaitForCryptoBarrier();
    const event = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "v2-next-page",
      text: "wait for next page",
    });
    await gateway.stub.testReleaseCryptoBarrier();

    expect(await (await pending).json()).toMatchObject({
      kind: "empty",
      events: [],
      nextCursor: 0,
    });
    expect(await (await readV2(gateway, deviceId, deviceGeneration)).json())
      .toMatchObject({
        kind: "events",
        events: [{ sequence: event.sequence }],
      });
  });

  it("does not return a device registration revoked after alarm work", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    await gateway.stub.testArmCryptoBarrier("device_register");
    const pending = appRequest(
      gateway,
      `/v1/relay/gateways/${gateway.gatewayId}/devices?protocolVersion=2`,
      { method: "POST", body: JSON.stringify({ deviceId }) },
    );
    await gateway.stub.testWaitForCryptoBarrier();
    expect(await gateway.stub.deleteDevice({ ...gateway.access, deviceId })).toBe(
      true,
    );
    await gateway.stub.testReleaseCryptoBarrier();

    expect((await pending).status).toBe(404);
  });
});

describe("quota-safe async edits", () => {
  it("does not report edit success after purge during event delivery", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Purge during edit delivery",
    });
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    hermes.send({
      type: "outbound",
      requestId: "purged-edit-source",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "purged-edit-target",
        content: "before purge",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });

    await gateway.stub.testArmCryptoBarrier("decrypt");
    const pending = gateway.stub
      .testEditHermesMessage({
        access: gateway.access,
        channelId: channel.channelId,
        messageId: "purged-edit-target",
        content: "must not report success",
      })
      .then(
        (value) => ({ value }),
        (error: unknown) => ({ error }),
      );
    await gateway.stub.testWaitForCryptoBarrier();
    expect(await gateway.stub.purge(gateway.access)).toBe(true);
    await gateway.stub.testReleaseCryptoBarrier();

    expect(await pending).toMatchObject({
      error: { message: "account_access_denied" },
    });
  });

  it("lets only one concurrent edit cross the final byte boundary", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Edit race",
    });
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    for (const messageId of ["edit-one", "edit-two"]) {
      hermes.send({
        type: "outbound",
        requestId: `create-${messageId}`,
        action: {
          op: "send",
          chat_id: channel.channelId,
          message_id: messageId,
          content: "x",
        },
      });
      expect(await hermes.next()).toMatchObject({ result: { success: true } });
    }
    const before = (await gateway.stub.getStatus(gateway.access)).activeDispatchBytes;
    const oldEncryptedMessageBytes = await runInDurableObject(
      gateway.stub,
      (_instance, state) =>
        state.storage.sql
          .exec<{ bytes: number }>(
            `SELECT LENGTH(nonce) + LENGTH(ciphertext) AS bytes
             FROM messages WHERE message_id IN ('edit-one', 'edit-two')
             ORDER BY message_id`,
          )
          .toArray()
          .map((row) => row.bytes),
    );
    expect(oldEncryptedMessageBytes).toHaveLength(2);
    expect(new Set(oldEncryptedMessageBytes).size).toBe(1);
    const intendedPlainPayloadBytes = (text: string): number =>
      new TextEncoder().encode(JSON.stringify({
        storageVersion: 1,
        fallbackText: text,
        rich: {
          textFormat: "plain",
          replyToMessageId: null,
          reactions: [],
        },
      })).byteLength;
    const intendedEncryptedBytes =
      12 + intendedPlainPayloadBytes("z".repeat(4_096)) + 16;
    const oneEditDelta = intendedEncryptedBytes * 2;
    const fillerBytes = MAX_CHANNEL_ACTIVE_BYTES - before - oneEditDelta;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      // Explicit synthetic active-charge boundary; retained ciphertext stays separate.
      state.storage.sql.exec("INSERT INTO active_event_refs VALUES(999999,?,?)",channel.channelId,fillerBytes);
    });
    await gateway.stub.testArmCryptoBarrier("edit");
    const attempts = ["edit-one", "edit-two"].map((messageId) =>
      gateway.stub.testEditHermesMessage({
        access: gateway.access,
        channelId: channel.channelId,
        messageId,
        content: "z".repeat(4_096),
      }).then(
        (value) => ({ ok: true as const, value }),
        (error: unknown) => ({ ok: false as const, error }),
      )
    );
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.testReleaseCryptoBarrier();
    const results = await Promise.all(attempts);
    expect(
      results.filter((result) =>
        result.ok && (result.value as { success?: boolean }).success === true
      ),
    ).toHaveLength(1);
    expect(
      results.filter((result) =>
        !result.ok && result.error instanceof Error && result.error.message === "outbound_temporarily_unavailable"
      ),
    ).toHaveLength(1);
    const status = await gateway.stub.getStatus(gateway.access);
    expect(status.undeliveredBytes).toBeLessThanOrEqual(MAX_UNDELIVERED_BYTES);
    expect(status.activeDispatchBytes).toBe(MAX_CHANNEL_ACTIVE_BYTES);
    hermes.close();
  }, 30_000);
});

async function openLive(
  accountId: string,
  gatewayId: string,
  deviceId: string,
): Promise<SocketDriver> {
  const response = await SELF.fetch(
    `https://relay.test/v1/relay/gateways/${gatewayId}/live?deviceId=${deviceId}`,
    {
      headers: {
        authorization: `Bearer test-account:${accountId}`,
        upgrade: "websocket",
      },
    },
  );
  if (response.status !== 101 || response.webSocket === null) {
    throw new Error(`live_upgrade_failed_${response.status}`);
  }
  response.webSocket.accept();
  return new SocketDriver(response.webSocket);
}

function appRequest(
  gateway: EnrolledGateway,
  path: string,
  init: RequestInit = {},
): Promise<Response> {
  const headers = new Headers(init.headers);
  headers.set(
    "authorization",
    `Bearer test-account:${gateway.accountId}`,
  );
  if (init.body !== undefined) headers.set("content-type", "application/json");
  return SELF.fetch(`https://relay.test${path}`, { ...init, headers });
}

async function registerV2(
  gateway: EnrolledGateway,
  deviceId: string,
): Promise<string> {
  const response = await appRequest(
    gateway,
    `/v1/relay/gateways/${gateway.gatewayId}/devices?protocolVersion=2`,
    { method: "POST", body: JSON.stringify({ deviceId }) },
  );
  if (response.status !== 201) {
    throw new Error(`v2_device_registration_failed_${response.status}`);
  }
  return (await response.json<{ deviceGeneration: string }>()).deviceGeneration;
}

function readV2(
  gateway: EnrolledGateway,
  deviceId: string,
  deviceGeneration: string,
): Promise<Response> {
  return appRequest(
    gateway,
    `/v1/relay/gateways/${gateway.gatewayId}/events` +
      `?protocolVersion=2&deviceId=${deviceId}` +
      `&deviceGeneration=${deviceGeneration}&after=0&limit=50`,
  );
}

interface InternalLiveInput {
  accountId: string;
  accountGeneration: string;
  gatewayId: string;
  gatewayGeneration: string;
  deviceId: string;
  method: string;
  path: string;
  expiresAt: number;
}

async function directLive(
  gateway: EnrolledGateway,
  requestInput: InternalLiveInput,
  signedInput: InternalLiveInput,
  key: string,
): Promise<Response> {
  const proof = await signInternalProof(signedInput, {
    ...env,
    RELAY_INTERNAL_PROOF_KEYS: key === testInternalKey
      ? env.RELAY_INTERNAL_PROOF_KEYS
      : JSON.stringify({ 1: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" }),
  }, signedInput.expiresAt - INTERNAL_PROOF_TTL_SECONDS);
  return gateway.stub.fetch(
    new Request(`https://gateway.test${requestInput.path}`, {
      method: requestInput.method,
      headers: {
        upgrade: "websocket",
        "x-unbound-account-id": requestInput.accountId,
        "x-unbound-account-generation": requestInput.accountGeneration,
        "x-unbound-gateway-id": requestInput.gatewayId,
        "x-unbound-gateway-generation": requestInput.gatewayGeneration,
        "x-unbound-device-id": requestInput.deviceId,
        "x-unbound-relay-internal-expires": String(requestInput.expiresAt),
        "x-unbound-relay-internal-proof": proof,
      },
    }),
  );
}

async function expectRpcFailure(
  promise: PromiseLike<unknown>,
  message: string,
): Promise<void> {
  let caught: unknown;
  try {
    await promise;
  } catch (error) {
    caught = error;
  }
  expect(caught).toMatchObject({ message });
}

async function socketResultOrClose(
  socket: SocketDriver,
): Promise<{ close: { code: number; reason: string } } | { frame: unknown }> {
  return Promise.race([
    socket.closed().then((close) => ({ close })),
    socket.next().then((frame) => ({ frame })),
  ]);
}
