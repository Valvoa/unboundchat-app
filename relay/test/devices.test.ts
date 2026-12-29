// SPDX-License-Identifier: MIT
import { storeLegacyOwnerBacklog, withFixtureHermesSocket } from "./stock-fixture";
import { env, runInDurableObject } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { signInternalProof } from "../src/crypto";
import { setPaidCloudPlan } from "./cloud-grant-fixture";
import { connectHermes, enrollGateway, SocketDriver, withControlledGatewayAlarms } from "./helpers";

describe("durable device acknowledgements", () => {
  it.each(["open", "closed", "closed-with-ack"])("keeps only active device debt after eight quiet days: %s", async mode => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Quiet socket" });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const socket = await openDeviceSocket(gateway, deviceId);
    const clock = vi.spyOn(Date, "now");
    const later = Date.now()+8*86400000;
    try {
      clock.mockReturnValue(later);
      await withControlledGatewayAlarms(gateway, async alarm => {
        if (mode !== "open") await runInDurableObject(gateway.stub, (_instance, state) => {
          for (const server of state.getWebSockets("app")) server.close(1000, "test_closed");
        });
        if (mode === "closed-with-ack") await gateway.stub.acknowledge({ ...gateway.access, deviceId, throughCursor: 0 });
        await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId,
          clientMessageId: "fresh-for-quiet-socket", text: "still owed" });
        await runInDurableObject(gateway.stub, async (_instance, state) => {
          state.storage.sql.exec("UPDATE retention_cleanup SET due=0");
          await alarm();
        });
        expect((await gateway.stub.getStatus(gateway.access)).retainedEventCount).toBe(mode === "closed" ? 0 : 1);
      });
    } finally { clock.mockRestore(); socket.close(); }
  });
  it("keeps ciphertext through delivery and the first ack, then scrubs on final ack", async () => {
    const gateway = await enrollGateway();
    await setPaidCloudPlan(gateway.stub);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Devices",
    });
    const firstDevice = crypto.randomUUID();
    const secondDevice = crypto.randomUUID();
    await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId: firstDevice,
    });
    await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId: secondDevice,
    });
    const firstSocket = await openDeviceSocket(gateway, firstDevice);
    const secondSocket = await openDeviceSocket(gateway, secondDevice);
    const submitted = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "two-device-message",
      text: "two devices must ack",
    });
    expect(await firstSocket.next()).toMatchObject({
      type: "event",
      event: { sequence: submitted.sequence },
    });
    expect(await secondSocket.next()).toMatchObject({
      type: "event",
      event: { sequence: submitted.sequence },
    });
    await expectStoredCopies(gateway, 1, true);

    await expectRpcFailure(
      gateway.stub.acknowledge({
        ...gateway.access,
        deviceId: firstDevice,
        throughCursor: submitted.sequence + 1,
      }),
      "invalid_ack_cursor",
    );
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId: firstDevice,
      throughCursor: submitted.sequence,
    });
    await expectStoredCopies(gateway, 1, true);

    const laterDevice = crypto.randomUUID();
    await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId: laterDevice,
    });
    expect(
      await gateway.stub.readEvents({
        ...gateway.access,
        deviceId: laterDevice,
        afterCursor: 0,
      }),
    ).toEqual({ events: [], nextCursor: 0 });
    await expectRpcFailure(
      gateway.stub.acknowledge({
        ...gateway.access,
        deviceId: laterDevice,
        throughCursor: submitted.sequence,
      }),
      "ack_event_not_owned",
    );
    expect(
      await gateway.stub.deleteDevice({ ...gateway.access, deviceId: laterDevice }),
    ).toBe(true);
    await expectRpcFailure(
      gateway.stub.acknowledge({
        ...gateway.access,
        deviceId: laterDevice,
        throughCursor: submitted.sequence,
      }),
      "device_not_found",
    );

    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId: secondDevice,
      throughCursor: submitted.sequence,
    });
    await expectStoredCopies(gateway, 0, false);
    await expect(
      gateway.stub.acknowledge({
        ...gateway.access,
        deviceId: firstDevice,
        throughCursor: 0,
      }),
    ).resolves.toEqual({ throughCursor: submitted.sequence });
    await expect(
      gateway.stub.acknowledge({
        ...gateway.access,
        deviceId: firstDevice,
        throughCursor: submitted.sequence,
      }),
    ).resolves.toEqual({ throughCursor: submitted.sequence });
    firstSocket.close();
    secondSocket.close();
  });

  it("scrubs Hermes ciphertext after final ack but preserves later edit identity", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Editable",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    hermes.send({
      type: "outbound",
      requestId: "editable-create",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "editable-message",
        content: "first body",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });

    const created = await gateway.stub.readEvents({
      ...gateway.access,
      deviceId,
      afterCursor: 0,
    });
    expect(created.events).toHaveLength(1);
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId,
      throughCursor: created.nextCursor,
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{
            direction: string;
            key_version: number | null;
            nonce: ArrayBuffer | null;
            ciphertext: ArrayBuffer | null;
          }>(
            `SELECT direction, key_version, nonce, ciphertext FROM messages
             WHERE channel_id = ? AND message_id = ?`,
            channel.channelId,
            "editable-message",
          )
          .one(),
      ).toEqual({
        direction: "hermes",
        key_version: null,
        nonce: null,
        ciphertext: null,
      });
    });

    expect(
      await gateway.stub.testEditHermesMessage({
        access: gateway.access,
        channelId: channel.channelId,
        messageId: "editable-message",
        content: "edited after ack",
      }),
    ).toEqual({ success: true });
    const edited = await gateway.stub.readEvents({
      ...gateway.access,
      deviceId,
      afterCursor: created.nextCursor,
    });
    expect(edited.events).toMatchObject([
      { type: "message_edited", content: "edited after ack" },
    ]);
    hermes.close();
  });

  it("stops waiting for a revoked device", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Revocation",
    });
    const firstDevice = crypto.randomUUID();
    const secondDevice = crypto.randomUUID();
    for (const deviceId of [firstDevice, secondDevice]) {
      await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    }
    const submitted = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "revoke-blocker",
      text: "revocation releases content",
    });
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId: firstDevice,
      throughCursor: submitted.sequence,
    });
    await expectStoredCopies(gateway, 1, true);
    expect(
      await gateway.stub.deleteDevice({ ...gateway.access, deviceId: secondDevice }),
    ).toBe(true);
    await expectStoredCopies(gateway, 0, false);
  });

  it("gives historical unbound Owner backlog to the first device but never to a later device", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Backstop",
    });
    const historicalInput = { channelId: channel.channelId,
      clientMessageId: "before-device", text: "expiry is the backstop" };
    await storeLegacyOwnerBacklog(gateway, historicalInput);
    const firstDevice = crypto.randomUUID();
    await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId: firstDevice,
    });
    expect(
      await gateway.stub.readEvents({
        ...gateway.access,
        deviceId: firstDevice,
        afterCursor: 0,
      }),
    ).toMatchObject({ events: [{ content: "expiry is the backstop" }] });
    const laterDevice = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: laterDevice });
    expect(await gateway.stub.readEvents({
      ...gateway.access,
      deviceId: laterDevice,
      afterCursor: 0,
    })).toEqual({ events: [], nextCursor: 0 });
    await expectStoredCopies(gateway, 1, true);
    await withFixtureHermesSocket(gateway, async socket => {
      socket.send({ type: "hello", platform: "relay", botId: "" });
      expect(await socket.next()).toMatchObject({ type: "descriptor" });
      const inbound = await socket.next() as { bufferId: string };
      expect(inbound).toMatchObject({ type: "inbound", event: { text: historicalInput.text } });
      socket.send({ type: "inbound_ack", bufferId: inbound.bufferId });
      await expect(socket.next(40)).rejects.toThrow("websocket_frame_timeout");
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM inbound_queue").one().n).toBe(0);
        expect(state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM app_events").one().n).toBe(1);
      });
    });
  });
});

async function openDeviceSocket(
  gateway: Awaited<ReturnType<typeof enrollGateway>>,
  deviceId: string,
): Promise<SocketDriver> {
  const expiresAt = Math.floor(Date.now() / 1_000) + 30;
  const internalProof = await signInternalProof({
    ...gateway.access,
    deviceId,
    method: "GET",
    path: "/v1/live-internal",
    expiresAt,
  }, env);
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
        "x-unbound-relay-internal-proof": internalProof,
      },
    },
  );
  if (response.webSocket === null) throw new Error("app_socket_missing");
  response.webSocket.accept();
  return new SocketDriver(response.webSocket);
}

async function expectStoredCopies(
  gateway: Awaited<ReturnType<typeof enrollGateway>>,
  events: number,
  messageCiphertextPresent: boolean,
): Promise<void> {
  await runInDurableObject(gateway.stub, (_instance, state) => {
    expect(
      state.storage.sql
        .exec<{ count: number }>("SELECT COUNT(*) AS count FROM app_events")
        .one().count,
    ).toBe(events);
    expect(
      state.storage.sql
        .exec<{ count: number }>("SELECT COUNT(*) AS count FROM push_dispatches")
        .one().count,
    ).toBe(0); // These fixtures are the owner's outgoing messages, hence silent.
    const message = state.storage.sql
      .exec<{ ciphertext: ArrayBuffer | null }>(
        "SELECT ciphertext FROM messages WHERE message_id = 'two-device-message' OR message_id = 'revoke-blocker' OR message_id = 'before-device'",
      )
      .toArray()[0];
    expect(message?.ciphertext != null).toBe(messageCiphertextPresent);
    expect(
      state.storage.sql
        .exec<{ count: number }>("SELECT COUNT(*) AS count FROM inbound_queue")
        .one().count,
    ).toBe(1);
  });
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
