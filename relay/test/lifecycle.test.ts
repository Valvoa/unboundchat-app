// SPDX-License-Identifier: MIT
import { connectStockFixtureHermes } from "./stock-fixture";
import { syntheticEnrollmentSelection, bindSyntheticTokenRoute } from "./helpers";
import {
  env,
  runDurableObjectAlarm,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { describe, expect, it } from "vitest";
import type { EnrollmentFailureStep } from "../src/enrollment-token";
import { connectHermes, enrollGateway } from "./helpers";

function bearer(accountId: string): string {
  return `Bearer test-account:${accountId}`;
}

async function issue(accountId: string): Promise<{
  enrollmentToken: string;
  expiresAt: number;
}> {
  const response = await SELF.fetch(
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
  expect(response.status).toBe(201);
  return response.json();
}

function redeem(
  enrollmentToken: string,
  gatewayId: string,
  failureAfter?: EnrollmentFailureStep,
): Promise<Response> {
  const headers = new Headers({
    authorization: "Bearer nous-like-oidc-token",
    "content-type": "application/json",
  });
  if (failureAfter !== undefined) {
    headers.set("x-test-fail-enrollment-after", failureAfter);
  }
  return SELF.fetch("https://relay.test/relay/enroll", {
    method: "POST",
    headers,
    body: JSON.stringify({ enrollmentToken, gatewayId }),
  });
}

describe("generation-fenced enrollment", () => {
  it("retries lost reservation and token-issue responses with the same operation", async () => {
    for (const step of ["reserve_account", "issue_token"] as const) {
      const accountId = crypto.randomUUID();
      const response = await SELF.fetch(
        "https://relay.test/v1/relay/enrollment-tokens",
        {
          method: "POST",
          headers: {
            authorization: bearer(accountId),
            "content-type": "application/json",
            "x-test-fail-enrollment-after": step,
          },
          body: "{}",
        },
      );
      expect(response.status).toBe(201);
      const token = (await response.json()) as {
        enrollmentToken: string;
      };
      expect(
        await env.RELAY_ACCOUNT.getByName(accountId).inspect(accountId),
      ).toEqual({ gateways: 0, pending: 1, deleting: false });
      const gatewayId = `gw-lost-${step}-${crypto.randomUUID()}`;
      expect((await redeem(token.enrollmentToken, gatewayId)).status).toBe(200);
      expect(
        await env.RELAY_ACCOUNT.getByName(accountId).inspect(accountId),
      ).toEqual({ gateways: 1, pending: 0, deleting: false });
    }
  });

  // A lost response is one lifecycle, rather than five sharing one deadline.
  it.each<EnrollmentFailureStep>([
    "begin_activation",
    "initialize_gateway",
    "commit_account",
    "activate_gateway",
    "register_directory",
  ])("resumes one credential set after a lost %s response", async (step) => {
    const accountId = crypto.randomUUID();
    const gatewayId = `gw-lost-${step}-${crypto.randomUUID()}`;
    const token = await issue(accountId);
    expect((await redeem(token.enrollmentToken, gatewayId, step)).status).toBe(
      503,
    );
    const recovered = await redeem(token.enrollmentToken, gatewayId);
    expect(recovered.status).toBe(200);
    const credentials = await recovered.json<{ gatewayId: string }>();
    const replay = await redeem(token.enrollmentToken, gatewayId);
    expect(replay.status).toBe(200);
    expect(await replay.json()).toEqual(credentials);
    expect(
      await env.RELAY_ACCOUNT.getByName(accountId).inspect(accountId),
    ).toEqual({ gateways: 1, pending: 0, deleting: false });
    expect(
      await env.GATEWAY_DIRECTORY.getByName(credentials.gatewayId).lookup(
        credentials.gatewayId,
      ),
    ).toMatchObject({ accountId, gatewayId: credentials.gatewayId });
    const renamedReplay = await redeem(
      token.enrollmentToken,
      `gw-second-${crypto.randomUUID()}`,
    );
    expect(renamedReplay.status).toBe(200);
    expect(await renamedReplay.json()).toEqual(credentials);
  });

  it("makes expiry terminal even when cleanup fails once", async () => {
    const accountId = crypto.randomUUID();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const id = env.ENROLLMENT_TOKEN.newUniqueId();
    const reservation = await account.reserveEnrollment({
      accountId,
      tokenDoId: id.toString(),
      tokenGeneration: crypto.randomUUID(),
      expiresInSeconds: 1,
      observedLifecycle: await account.getIssuanceLifecycle(accountId),
    });
    if (!reservation.ok) throw new Error("test_reservation_failed");
    const token = env.ENROLLMENT_TOKEN.get(id);
    await token.issue({
      accountId: reservation.accountId,
      accountGeneration: reservation.accountGeneration,
      reservationId: reservation.reservationId,
      tokenDoId: reservation.tokenDoId,
      tokenGeneration: reservation.tokenGeneration,
      expiresInSeconds: 1,
    });
    await runInDurableObject(token, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE enrollment_token SET expires_at = 0 WHERE singleton = 1",
      );
    });
    await token.testFailNextCleanup("account");
    expect(await runDurableObjectAlarm(token)).toBe(true);
    expect(await token.inspect()).toMatchObject({ state: "EXPIRED" });
    await runInDurableObject(account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ token_terminal: number }>(
            "SELECT token_terminal FROM reservations WHERE token_do_id = ?",
            id.toString(),
          )
          .one().token_terminal,
      ).toBe(0);
    });
    expect(await runDurableObjectAlarm(token)).toBe(true);
    expect(await token.inspect()).toMatchObject({ state: "EXPIRED" });
    expect(await account.inspect(accountId)).toMatchObject({ pending: 0 });
    await runInDurableObject(account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM reservations
             WHERE reservation_id = ? AND token_do_id = ?
               AND token_generation = ?`,
            reservation.reservationId,
            id.toString(),
            reservation.tokenGeneration,
          )
          .one().count,
      ).toBe(0);
    });
  });

  it("finishes expiry after the account lifecycle is already gone", async () => {
    const accountId = crypto.randomUUID();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const id = env.ENROLLMENT_TOKEN.newUniqueId();
    const reservation = await account.reserveEnrollment({
      accountId,
      tokenDoId: id.toString(),
      tokenGeneration: crypto.randomUUID(),
      expiresInSeconds: 300,
      observedLifecycle: await account.getIssuanceLifecycle(accountId),
    });
    if (!reservation.ok) throw new Error("test_reservation_failed");
    const token = env.ENROLLMENT_TOKEN.get(id);
    await token.issue({
      ...reservation,
      expiresInSeconds: 300,
    });
    expect(await account.beginDeletion(
      accountId,
      reservation.accountGeneration,
    )).toMatchObject({
      state: "DELETING",
    });
    expect(await account.cancelReservation(reservation)).toBe(true);
    expect(
      await account.finishDeletion({
        accountId,
        accountGeneration: reservation.accountGeneration,
      }),
    ).toBe(true);
    await runInDurableObject(token, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE enrollment_token SET expires_at = 0 WHERE singleton = 1",
      );
    });
    expect(await runDurableObjectAlarm(token)).toBe(true);
    expect(await token.inspect()).toEqual({
      state: "EXPIRED",
      tokenGeneration: reservation.tokenGeneration,
    });
  });

  it("never purges a claimed gateway when expiry cleanup retries", async () => {
    const accountId = crypto.randomUUID();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const id = env.ENROLLMENT_TOKEN.newUniqueId();
    const reservation = await account.reserveEnrollment({
      accountId,
      tokenDoId: id.toString(),
      tokenGeneration: crypto.randomUUID(),
      expiresInSeconds: 300,
      observedLifecycle: await account.getIssuanceLifecycle(accountId),
    });
    if (!reservation.ok) throw new Error("test_reservation_failed");
    const token = env.ENROLLMENT_TOKEN.get(id);
    const issued = await token.issue({
      ...reservation,
      expiresInSeconds: 300,
    });
    const secret = issued.enrollmentToken.split(".")[1];
    if (secret === undefined) throw new Error("test_token_shape_invalid");
    const gatewayId = `gw-claimed-expiry-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(token, gatewayId);
    expect(await token.redeem({ envelope: syntheticEnrollmentSelection, secret, gatewayId })).toMatchObject({ gatewayId });
    const access = await account.getActiveGateway(accountId, gatewayId);
    if (access === null) throw new Error("test_gateway_access_missing");
    await runInDurableObject(token, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE enrollment_token SET expires_at = 0 WHERE singleton = 1",
      );
    });
    await token.testFailNextCleanup("account");
    expect(await runDurableObjectAlarm(token)).toBe(true);
    expect(await env.GATEWAY_RELAY.getByName(gatewayId).getStatus(access))
      .toMatchObject({ state: "active" });
    expect(await runDurableObjectAlarm(token)).toBe(true);
    expect(await env.GATEWAY_RELAY.getByName(gatewayId).getStatus(access))
      .toMatchObject({ state: "active" });
    expect(await env.GATEWAY_DIRECTORY.getByName(gatewayId).lookup(gatewayId))
      .toEqual(access);
  });

  it("rejects delayed old calls after a fresh account lifecycle starts", async () => {
    const accountId = crypto.randomUUID();
    const oldGateway = await enrollGateway(accountId);
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const oldFence = await account.getGatewayForDeletion(
      accountId,
      oldGateway.gatewayId,
    );
    if (oldFence === null) throw new Error("old_fence_missing");
    const oldObservedLifecycle = await account.getIssuanceLifecycle(accountId);

    const deleted = await SELF.fetch("https://relay.test/v1/relay/account", {
      method: "DELETE",
      headers: {
        authorization: bearer(accountId),
        "if-match": `"${oldGateway.access.accountGeneration}"`,
      },
    });
    expect(deleted.status).toBe(204);
    const freshGateway = await enrollGateway(
      accountId,
      `gw-fresh-${crypto.randomUUID()}`,
    );
    expect(freshGateway.access.accountGeneration).not.toBe(
      oldGateway.access.accountGeneration,
    );

    expect(
      await account.reserveEnrollment({
        accountId,
        tokenDoId: env.ENROLLMENT_TOKEN.newUniqueId().toString(),
        tokenGeneration: crypto.randomUUID(),
        expiresInSeconds: 300,
        observedLifecycle: oldObservedLifecycle,
      }),
    ).toEqual({ ok: false, code: "account_lifecycle_changed" });

    expect(await account.cancelReservation(oldFence)).toBe(false);
    expect(await account.markGatewayTerminal(oldFence)).toBe(false);
    expect(
      await env.GATEWAY_DIRECTORY.getByName(oldGateway.gatewayId).register(
        oldGateway.access,
      ),
    ).toBe(false);
    expect(
      await oldGateway.stub.initializeEnrollment({
        ...oldGateway.access,
        activationId: oldFence.activationId,
        secret: oldGateway.secret,
        deliveryKey: oldGateway.deliveryKey,
        tenant: oldGateway.tenant,
        ownerId: crypto.randomUUID(),
      }),
    ).toBe(false);
    expect(await oldGateway.stub.purge(oldGateway.access)).toBe(true);
    expect(await freshGateway.stub.getStatus(freshGateway.access)).toMatchObject({
      state: "active",
    });
    await runInDurableObject(
      env.GATEWAY_DIRECTORY.getByName(oldGateway.gatewayId),
      async (_instance, state) => {
        const tombstone = await state.storage.get<Record<string, unknown>>(
          "directory",
        );
        expect(tombstone).toEqual({
          state: "TOMBSTONED",
          accountId: oldGateway.access.accountId,
          accountGeneration: oldGateway.access.accountGeneration,
          gatewayId: oldGateway.gatewayId,
          gatewayGeneration: oldGateway.access.gatewayGeneration,
          operationId: null,
        });
      },
    );
  });
});

describe("retry-safe deletion", () => {
  it("finishes a reservation whose token issue response never existed", async () => {
    const accountId = crypto.randomUUID();
    const tokenId = env.ENROLLMENT_TOKEN.newUniqueId();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const reservation = await account.reserveEnrollment({
        accountId,
        tokenDoId: tokenId.toString(),
        tokenGeneration: crypto.randomUUID(),
        expiresInSeconds: 300,
        observedLifecycle: await account.getIssuanceLifecycle(accountId),
      });
    if (!reservation.ok) throw new Error("test_reservation_failed");
    const response = await SELF.fetch("https://relay.test/v1/relay/account", {
      method: "DELETE",
      headers: {
        authorization: bearer(accountId),
        "if-match": `"${reservation.accountGeneration}"`,
      },
    });
    expect(response.status).toBe(204);
    expect(await env.ENROLLMENT_TOKEN.get(tokenId).inspect()).toMatchObject({
      state: "INVALIDATED",
      tokenGeneration: reservation.tokenGeneration,
    });
    expect(await env.RELAY_ACCOUNT.getByName(accountId).inspect(accountId)).toEqual({
      gateways: 0,
      pending: 0,
      deleting: false,
    });
  });

  it("resumes account deletion after every lost external response", async () => {
    const steps = [
      "invalidate_token",
      "mark_token_terminal",
      "tombstone_directory",
      "purge_gateway",
      "mark_gateway_terminal",
    ] as const;
    for (const step of steps) {
      const accountId = crypto.randomUUID();
      const gateway = await enrollGateway(accountId);
      const failed = await SELF.fetch("https://relay.test/v1/relay/account", {
        method: "DELETE",
        headers: {
          authorization: bearer(accountId),
          "if-match": `"${gateway.access.accountGeneration}"`,
          "x-test-fail-deletion-after": step,
        },
      });
      expect(failed.status).toBe(503);
      for (let retry = 0; retry < 2; retry += 1) {
        const response = await SELF.fetch(
          "https://relay.test/v1/relay/account",
          {
            method: "DELETE",
            headers: {
              authorization: bearer(accountId),
              "if-match": `"${gateway.access.accountGeneration}"`,
            },
          },
        );
        expect(response.status).toBe(204);
      }
      expect(await env.RELAY_ACCOUNT.getByName(accountId).inspect(accountId)).toEqual({
        gateways: 0,
        pending: 0,
        deleting: false,
      });
      expect(
        await env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId).lookup(
          gateway.gatewayId,
        ),
      ).toBeNull();
    }
  });

  it("resumes owned gateway deletion after every lost external response", async () => {
    const steps = [
      "tombstone_directory",
      "purge_gateway",
      "mark_gateway_terminal",
    ] as const;
    for (const step of steps) {
      const accountId = crypto.randomUUID();
      const gateway = await enrollGateway(accountId);
      const failed = await SELF.fetch(
        `https://relay.test/v1/relay/gateways/${gateway.gatewayId}`,
        {
          method: "DELETE",
          headers: {
            authorization: bearer(accountId),
            "x-test-fail-deletion-after": step,
          },
        },
      );
      expect(failed.status).toBe(503);
      for (let retry = 0; retry < 2; retry += 1) {
        const response = await SELF.fetch(
          `https://relay.test/v1/relay/gateways/${gateway.gatewayId}`,
          {
            method: "DELETE",
            headers: { authorization: bearer(accountId) },
          },
        );
        expect(response.status).toBe(204);
      }
      expect(
        await env.RELAY_ACCOUNT.getByName(accountId).ownsGateway(
          accountId,
          gateway.gatewayId,
        ),
      ).toBe(false);
      expect(
        await env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId).lookup(
          gateway.gatewayId,
        ),
      ).toBeNull();
    }
  });
});

describe("crypto await fences", () => {
  it("does not insert a user message after channel deletion", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Race",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

    await gateway.stub.testArmCryptoBarrier("submit");
    const pending = captureRpcFailure(gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "raced-submit",
      text: "must disappear",
    }));
    await gateway.stub.testWaitForCryptoBarrier();
    expect(
      await gateway.stub.deleteChannel({
        ...gateway.access,
        channelId: channel.channelId,
      }),
    ).toBe(true);
    await gateway.stub.testReleaseCryptoBarrier();
    await expectRpcFailure(pending, "channel_not_found");
    await expectNoContentRows(gateway.stub);
  });

  it("does not insert a user message after gateway deletion", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Gateway race",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

    await gateway.stub.testArmCryptoBarrier("submit");
    const pending = captureRpcFailure(gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "gateway-raced-submit",
      text: "must disappear",
    }));
    await gateway.stub.testWaitForCryptoBarrier();
    expect(await gateway.stub.purge(gateway.access)).toBe(true);
    await gateway.stub.testReleaseCryptoBarrier();
    await expectRpcFailure(pending, "account_access_denied");
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ gateway_id: string }>(
            "SELECT gateway_id FROM gateway_tombstones WHERE singleton = 1",
          )
          .one().gateway_id,
      ).toBe(gateway.gatewayId);
    });
  });

  it("does not insert Hermes create or edit after channel deletion", async () => {
    for (const operation of ["create", "edit"] as const) {
      const gateway = await enrollGateway();
      const channel = await gateway.stub.createChannel({
        ...gateway.access,
        displayName: operation,
      });
      const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      await hermes.next();
      if (operation === "edit") {
        hermes.send({
          type: "outbound",
          requestId: "before-edit",
          action: {
            op: "send",
            chat_id: channel.channelId,
            message_id: "editable",
            content: "before",
          },
        });
        await hermes.next();
      }
      await gateway.stub.testArmCryptoBarrier(operation);
      hermes.send({
        type: "outbound",
        requestId: `raced-${operation}`,
        action: operation === "create"
          ? { op: "send", chat_id: channel.channelId, content: "late create" }
          : {
              op: "edit",
              chat_id: channel.channelId,
              message_id: "editable",
              content: "late edit",
            },
      });
      await gateway.stub.testWaitForCryptoBarrier();
      expect(
        await gateway.stub.deleteChannel({
          ...gateway.access,
          channelId: channel.channelId,
        }),
      ).toBe(true);
      await gateway.stub.testReleaseCryptoBarrier();
      expect(await hermes.next()).toMatchObject({
        result: { success: false },
      });
      await expectNoContentRows(gateway.stub);
      hermes.close();
    }
  });

  it("returns no decrypted content after gateway purge", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Decrypt",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "decrypt-race",
      text: "must never return",
    });
    await gateway.stub.testArmCryptoBarrier("decrypt");
    const pending = captureRpcFailure(gateway.stub.readEvents({
      ...gateway.access,
      afterCursor: 0,
    }));
    await gateway.stub.testWaitForCryptoBarrier();
    expect(await gateway.stub.purge(gateway.access)).toBe(true);
    await gateway.stub.testReleaseCryptoBarrier();
    await expectRpcFailure(pending, "account_access_denied");
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ gateway_id: string; gateway_generation: string }>(
            `SELECT gateway_id, gateway_generation FROM gateway_tombstones
             WHERE singleton = 1`,
          )
          .one(),
      ).toEqual({
        gateway_id: gateway.gatewayId,
        gateway_generation: gateway.access.gatewayGeneration,
      });
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM gateway_meta",
          )
          .one().count,
      ).toBe(0);
    });
  });

  it("sends no decrypted inbound content after gateway purge", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Hermes decrypt",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "hermes-decrypt-race",
      text: "must never be sent",
    });
    const hermes = await connectStockFixtureHermes(gateway);
    await gateway.stub.testArmCryptoBarrier("decrypt");
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    expect(await hermes.next()).toMatchObject({ type: "descriptor" });
    await gateway.stub.testWaitForCryptoBarrier();
    const nextFrame = hermes.next(100).then(
      (value) => ({ value }),
      (error: unknown) => ({ error }),
    );
    expect(await gateway.stub.purge(gateway.access)).toBe(true);
    await gateway.stub.testReleaseCryptoBarrier();
    expect(await nextFrame).toMatchObject({
      error: { message: "websocket_frame_timeout" },
    });
    await expect(hermes.closed()).resolves.toMatchObject({ code: 4401 });
  });
});

async function expectNoContentRows(
  stub: DurableObjectStub<import("../src").GatewayRelay>,
): Promise<void> {
  await runInDurableObject(stub, (_instance, state) => {
    for (const table of ["messages", "inbound_queue", "app_events"] as const) {
      expect(
        state.storage.sql
          .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
          .one().count,
      ).toBe(0);
    }
  });
}

async function expectRpcFailure(
  promise: Promise<unknown>,
  message: string,
): Promise<void> {
  const caught = await promise;
  expect(caught).toMatchObject({ message });
}

function captureRpcFailure(promise: PromiseLike<unknown>): Promise<unknown> {
  return Promise.resolve(promise).then(
    () => null,
    (error: unknown) => error,
  );
}
