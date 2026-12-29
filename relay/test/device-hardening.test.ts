// SPDX-License-Identifier: MIT
import { runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { enrollGateway, SocketDriver } from "./helpers";
import { storeLegacyHermesHistory } from "./stock-fixture";

describe("race-safe devices", () => {
  it("schedules an alarm for device-only state", async () => {
    const gateway = await enrollGateway();
    await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId: crypto.randomUUID(),
    });
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      expect(await state.storage.getAlarm()).not.toBeNull();
    });
  });

  it("acks mixed good and corrupt rows without leaving ciphertext", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Corrupt ack",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const first = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "corrupt-one",
      text: "one",
    });
    const second = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "good-two",
      text: "two",
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE app_events SET key_version = 999 WHERE sequence = ?",
        first.sequence,
      );
    });
    await expect(
      gateway.stub.acknowledge({
        ...gateway.access,
        deviceId,
        throughCursor: second.sequence,
      }),
    ).resolves.toEqual({ throughCursor: second.sequence });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM app_events")
          .one().count,
      ).toBe(0);
      expect(
        state.storage.sql
          .exec<{ last_ack_cursor: number }>(
            "SELECT last_ack_cursor FROM devices WHERE device_id = ?",
            deviceId,
          )
          .one().last_ack_cursor,
      ).toBe(second.sequence);
    });
  });

  it("never gives post-first-device recipientless events to a later device", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Permanent snapshot",
    });
    const first = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: first });
    expect(await gateway.stub.deleteDevice({ ...gateway.access, deviceId: first }))
      .toBe(true);
    const event = await storeLegacyHermesHistory(gateway, {
      channelId: channel.channelId,
      clientMessageId: "after-first-gone",
      text: "no later inheritance",
    });
    const later = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: later });
    expect(
      await gateway.stub.readEvents({
        ...gateway.access,
        deviceId: later,
        afterCursor: 0,
      }),
    ).toEqual({ events: [], nextCursor: 0 });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ snapshot_count: number }>(
            "SELECT snapshot_count FROM app_events WHERE sequence = ?",
            event.sequence,
          )
          .one().snapshot_count,
      ).toBe(0);
      expect(
        state.storage.sql
          .exec<{ first_device_registered: number }>(
            "SELECT first_device_registered FROM gateway_meta WHERE singleton = 1",
          )
          .one().first_device_registered,
      ).toBe(1);
    });
  });

  it("closes revoked and expired device sockets before later delivery", async () => {
    for (const state of ["revoked", "expired"] as const) {
      const accountId = crypto.randomUUID();
      const gateway = await enrollGateway(accountId);
      const deviceId = crypto.randomUUID();
      await gateway.stub.registerDevice({ ...gateway.access, deviceId });
      const socket = await openLive(accountId, gateway.gatewayId, deviceId);
      const closed = socket.closed();
      if (state === "revoked") {
        expect(
          await gateway.stub.deleteDevice({ ...gateway.access, deviceId }),
        ).toBe(true);
      } else {
        await runInDurableObject(gateway.stub, (_instance, storage) => {
          storage.storage.sql.exec(
            "UPDATE devices SET expires_at = 0 WHERE device_id = ?",
            deviceId,
          );
        });
        expect(await gateway.stub.getStatus(gateway.access)).toMatchObject({
          deviceCount: 0,
        });
      }
      expect(await closed).toMatchObject({ code: 4404 });
    }
  });

  it("rechecks device and recipient state after live decryption", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Live race",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const socket = await openLive(accountId, gateway.gatewayId, deviceId);
    await gateway.stub.testArmCryptoBarrier("decrypt");
    const pending = gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "live-revoke-race",
      text: "never send after revoke",
    });
    const observed = pending.then(value => ({ value }), error => ({ error }));
    await gateway.stub.testWaitForCryptoBarrier();
    expect(await gateway.stub.deleteDevice({ ...gateway.access, deviceId })).toBe(
      true,
    );
    await gateway.stub.testReleaseCryptoBarrier();
    expect(await observed).not.toHaveProperty("error");
    await expect(pending).resolves.toMatchObject({
      messageId: "live-revoke-race",
    });
    expect(await socket.closed()).toMatchObject({ code: 4404 });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM app_events")
          .one().count,
      ).toBe(0);
    });
  });

  it("does not strand an event racing an acknowledgement", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Ack race",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const first = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "ack-before-race",
      text: "first",
    });
    await gateway.stub.testArmCryptoBarrier("submit");
    const pending = gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "ack-after-race",
      text: "second",
    });
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId,
      throughCursor: first.sequence,
    });
    await gateway.stub.testReleaseCryptoBarrier();
    const second = await pending;
    expect(
      (await gateway.stub.readEvents({
        ...gateway.access,
        deviceId,
        afterCursor: first.sequence,
      })).events.map((event) => event.sequence),
    ).toEqual([second.sequence]);
  });

  it("does not return content acknowledged while that device decrypts", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Ack during decrypt",
    });
    const acknowledgingDevice = crypto.randomUUID();
    const retainingDevice = crypto.randomUUID();
    await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId: acknowledgingDevice,
    });

    await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId: retainingDevice,
    });
    const submitted = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "ack-during-decrypt",
      text: "must not escape after ack",
    });

    await gateway.stub.testArmCryptoBarrier("decrypt");
    const pendingRead = expectRpcFailure(
      gateway.stub.readEvents({
        ...gateway.access,
        deviceId: acknowledgingDevice,
        afterCursor: 0,
      }),
      "retained_content_unavailable",
    );
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId: acknowledgingDevice,
      throughCursor: submitted.sequence,
    });
    await gateway.stub.testReleaseCryptoBarrier();

    await pendingRead;
    expect(
      (await gateway.stub.readEvents({
        ...gateway.access,
        deviceId: retainingDevice,
        afterCursor: 0,
      })).events.map((event) => event.content),
    ).toEqual(["must not escape after ack"]);
  });

  it("revalidates earlier events after the complete page decrypts", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Page ack race",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const first = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "page-race-first",
      text: "first must not escape",
    });
    const second = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "page-race-second",
      text: "second remains",
    });

    await gateway.stub.testArmCryptoBarrier("read_page");
    const pendingRead = expectRpcFailure(
      gateway.stub.readEvents({
        ...gateway.access,
        deviceId,
        afterCursor: 0,
        limit: 2,
      }),
      "retained_content_unavailable",
    );
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId,
      throughCursor: first.sequence,
    });
    await gateway.stub.testReleaseCryptoBarrier();

    await pendingRead;
    expect(
      (await gateway.stub.readEvents({
        ...gateway.access,
        deviceId,
        afterCursor: 0,
      })).events.map((event) => event.sequence),
    ).toEqual([second.sequence]);
  });

  it("never resurrects a token update racing an explicit revoke", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await gateway.stub.registerPushToken({
      ...gateway.access,
      deviceId,
      provider: "fcm",
      token: "original-private-token",
    });

    await gateway.stub.testArmCryptoBarrier("device_push");
    const pending = expectRpcFailure(
      gateway.stub.registerPushToken({
        ...gateway.access,
        deviceId,
        provider: "fcm",
        token: "racing-private-replacement",
      }),
      "device_not_found",
    );
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.revokePushToken({ ...gateway.access, deviceId });
    await gateway.stub.testReleaseCryptoBarrier();

    await pending;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM device_push_registrations",
          )
          .one().count,
      ).toBe(0);
    });
  });

  it("never resurrects a token update racing device revocation", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await gateway.stub.registerPushToken({
      ...gateway.access,
      deviceId,
      provider: "fcm",
      token: "device-race-original-token",
    });

    await gateway.stub.testArmCryptoBarrier("device_push");
    const pending = expectRpcFailure(
      gateway.stub.registerPushToken({
        ...gateway.access,
        deviceId,
        provider: "fcm",
        token: "device-race-replacement-token",
      }),
      "device_not_found",
    );
    await gateway.stub.testWaitForCryptoBarrier();
    expect(await gateway.stub.deleteDevice({ ...gateway.access, deviceId })).toBe(
      true,
    );
    await gateway.stub.testReleaseCryptoBarrier();

    await pending;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM device_push_registrations",
          )
          .one().count,
      ).toBe(0);
    });
  });

  it("never carries a token update into a re-registered device life", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    let priorGeneration = "";
    await runInDurableObject(gateway.stub, (_instance, state) => {
      priorGeneration = state.storage.sql
        .exec<{ device_generation: string }>(
          "SELECT device_generation FROM devices WHERE device_id = ?",
          deviceId,
        )
        .one().device_generation;
    });

    await gateway.stub.testArmCryptoBarrier("device_push");
    const pending = expectRpcFailure(
      gateway.stub.registerPushToken({
        ...gateway.access,
        deviceId,
        provider: "fcm",
        token: "expired-device-life-token",
      }),
      "device_not_found",
    );
    await gateway.stub.testWaitForCryptoBarrier();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE devices SET expires_at = 0 WHERE device_id = ?",
        deviceId,
      );
    });
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await gateway.stub.testReleaseCryptoBarrier();

    await pending;
    await expect(
      gateway.stub.testReadPushRegistration({ ...gateway.access, deviceId }),
    ).resolves.toBeNull();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const currentGeneration = state.storage.sql
        .exec<{ device_generation: string }>(
          "SELECT device_generation FROM devices WHERE device_id = ?",
          deviceId,
        )
        .one().device_generation;
      expect(currentGeneration).not.toBe(priorGeneration);
    });
  });

  it("advances the public device lifecycle marker on immediate re-registration", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const forcedCreatedAt = Date.now() + 60_000;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE devices SET created_at = ? WHERE device_id = ?",
        forcedCreatedAt,
        deviceId,
      );
    });
    expect(await gateway.stub.deleteDevice({ ...gateway.access, deviceId })).toBe(
      true,
    );

    const reactivated = await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId,
    });

    expect(reactivated.createdAt).toBe(forcedCreatedAt + 1);
  });

  it("accepts a token update across benign ACK and lease renewal races", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Push revision isolation",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const event = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "push-benign-race",
      text: "ack and renew must not reject push",
    });

    await gateway.stub.testArmCryptoBarrier("device_push");
    const pending = gateway.stub.registerPushToken({
      ...gateway.access,
      deviceId,
      provider: "fcm",
      token: "benign-race-private-token",
    });
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId,
      throughCursor: event.sequence,
    });
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await gateway.stub.testReleaseCryptoBarrier();

    await expect(pending).resolves.toBeUndefined();
    await expect(
      gateway.stub.testReadPushRegistration({ ...gateway.access, deviceId }),
    ).resolves.toEqual({
      provider: "fcm",
      token: "benign-race-private-token",
      tokenRevision: 1,
    });
  });

  it("binds the sealed and routing providers and rejects a tampered pair", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await gateway.stub.registerPushToken({
      ...gateway.access,
      deviceId,
      provider: "fcm",
      token: "provider-pair-private-token",
    });

    await expect(
      gateway.stub.testReadPushRegistration({ ...gateway.access, deviceId }),
    ).resolves.toEqual({
      provider: "fcm",
      token: "provider-pair-private-token",
      tokenRevision: 1,
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE device_push_registrations SET provider = 'apns' WHERE device_id = ?",
        deviceId,
      );
    });

    await expectRpcFailure(
      gateway.stub.testReadPushRegistration({ ...gateway.access, deviceId }),
      "push_registration_invalid",
    );
  });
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
