// SPDX-License-Identifier: MIT
import { connectStockFixtureHermes } from "./stock-fixture";
import { env, evictDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { buildWakePayload } from "../src";
import {
  connectHermes,
  enrollGateway,
  hermesAuthToken,
} from "./helpers";

describe("app/domain safety", () => {
  it("pages ordered events and denies every wrong-account operation", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "General",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

    for (let index = 1; index <= 3; index += 1) {
      await gateway.stub.submitUserMessage({
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: `message-${index}`,
        text: `secret sample ${index}`,
      });
    }

    const firstPage = await gateway.stub.readEvents({
      ...gateway.access,
      afterCursor: 0,
      limit: 2,
    });
    const secondPage = await gateway.stub.readEvents({
      ...gateway.access,
      afterCursor: firstPage.nextCursor,
      limit: 2,
    });
    expect(firstPage.events.map((event) => event.sequence)).toEqual([1, 2]);
    expect(secondPage.events.map((event) => event.sequence)).toEqual([3]);
    expect(secondPage.nextCursor).toBe(3);

    const wrong = "different-account";
    const wrongAccess = { ...gateway.access, accountId: wrong };
    await expectRpcError(
      gateway.stub.listChannels(wrongAccess),
      "account_access_denied",
    );
    await expectRpcError(
      gateway.stub.createChannel({ ...wrongAccess, displayName: "Hidden" }),
      "account_access_denied",
    );
    await expectRpcError(
      gateway.stub.submitUserMessage({
        ...wrongAccess,
        channelId: channel.channelId,
        clientMessageId: "stolen",
        text: "no",
      }),
      "account_access_denied",
    );
    await expectRpcError(
      gateway.stub.readEvents({ ...wrongAccess, afterCursor: 0 }),
      "account_access_denied",
    );
    await expectRpcError(
      gateway.stub.readPushDispatches(wrongAccess),
      "account_access_denied",
    );
    await expectRpcError(gateway.stub.revoke(wrongAccess), "account_access_denied");

    const appUpgrade = await gateway.stub.fetch(
      "https://gateway.test/v1/live-internal",
      {
        headers: {
          upgrade: "websocket",
          "x-unbound-account-id": wrong,
          "x-unbound-device-id": "44444444-4444-4444-8444-444444444444",
        },
      },
    );
    expect(appUpgrade.status).toBe(404);
  });

  it("stores only data-only push hints", async () => {
    const payload = buildWakePayload({
      gatewayId: "gw-host",
      channelId: "channel-id",
      eventId: "event-id",
      sequence: 9,
    });
    expect(payload).toEqual({
      eventType: "unbound_relay_event",
      gatewayId: "gw-host",
      channelId: "channel-id",
      eventId: "event-id",
      cursor: 9,
    });

    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "General",
    });
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    hermes.send({ type: "outbound", requestId: "sample-message", action: {
      op: "send", chat_id: channel.channelId, content: "USER PRIVATE TEXT AND MODEL OUTPUT",
    } });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    hermes.close();
    const dispatches = await gateway.stub.readPushDispatches({
      ...gateway.access,
    });
    expect(dispatches).toHaveLength(1);
    expect(Object.keys(dispatches[0]?.payload ?? {}).sort()).toEqual(
      ["channelId", "cursor", "eventId", "eventType", "gatewayId"].sort(),
    );
    const serialized = JSON.stringify(dispatches);
    expect(serialized).not.toContain("USER PRIVATE TEXT");
    expect(serialized).not.toContain("MODEL OUTPUT");
    expect(serialized).not.toMatch(/"(?:content|text|body|title)"/);
  });

  it("deduplicates concurrent retries and rejects a changed idempotency payload", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "General",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const input = {
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "same-client-message",
      text: "same text",
    };

    const [first, second] = await Promise.all([
      gateway.stub.submitUserMessage(input),
      gateway.stub.submitUserMessage(input),
    ]);
    expect(second).toEqual(first);
    expect(
      (await gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 }))
        .events,
    ).toHaveLength(1);

    await expectRpcError(
      gateway.stub.submitUserMessage({ ...input, text: "changed text" }),
      "idempotency_conflict",
    );
  });

  it("uses Unicode characters for the advertised message limit", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "General",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const atLimit = "😀".repeat(4096);
    await expect(
      gateway.stub.submitUserMessage({
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: "unicode-at-limit",
        text: atLimit,
      }),
    ).resolves.toMatchObject({ messageId: "unicode-at-limit" });
    await expectRpcError(
      gateway.stub.submitUserMessage({
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: "unicode-over-limit",
        text: `${atLimit}😀`,
      }),
      "invalid_message",
    );
  });

  it("survives Durable Object eviction", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "General",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const submitted = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "durable-message",
      text: "survive",
    });

    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const freshStub = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    expect(await freshStub.listChannels(gateway.access)).toEqual([channel]);
    expect(
      await freshStub.submitUserMessage({
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: "durable-message",
        text: "survive",
      }),
    ).toEqual(submitted);
    expect(
      (await freshStub.readEvents({ ...gateway.access, afterCursor: 0 })).events,
    ).toHaveLength(1);
    const hermes = await connectStockFixtureHermes(gateway);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    expect(await hermes.next()).toMatchObject({
      type: "inbound",
      bufferId: submitted.bufferId,
      event: { message_id: "durable-message" },
    });
    hermes.close();
  });
});

async function expectRpcError(
  promise: PromiseLike<unknown>,
  expectedMessage: string,
): Promise<void> {
  let caught: unknown;
  try {
    await promise;
  } catch (error) {
    caught = error;
  }
  expect(caught).toMatchObject({ message: expectedMessage });
}

describe("gateway auth and revocation", () => {
  it("rejects malformed, expired, far-future, and bad signatures", async () => {
    expect(
      (
        await SELF.fetch("https://relay.test/relay", {
          headers: { upgrade: "websocket" },
        })
      ).status,
    ).toBe(401);

    const gateway = await enrollGateway();
    const expired = await hermesAuthToken(
      gateway.gatewayId,
      gateway.secret,
      Math.floor(Date.now() / 1000) - 1,
    );
    const future = await hermesAuthToken(
      gateway.gatewayId,
      gateway.secret,
      Math.floor(Date.now() / 1000) + 600,
    );
    for (const token of [expired, future]) {
      const response = await SELF.fetch("https://relay.test/relay", {
        headers: { upgrade: "websocket", authorization: `Bearer ${token}` },
      });
      expect(response.status).toBe(401);
      expect(response.webSocket).toBeNull();
    }
    const badToken = await hermesAuthToken(gateway.gatewayId, "wrong-secret");
    const bad = await SELF.fetch("https://relay.test/relay", {
      headers: {
        upgrade: "websocket",
        authorization: `Bearer ${badToken}`,
      },
    });
    expect(bad.status).toBe(401);
    expect(bad.webSocket).toBeNull();
  });

  it("never creates a socket for failed authentication", async () => {
    const gateway = await enrollGateway();
    const badToken = await hermesAuthToken(gateway.gatewayId, "wrong-secret");
    const bad = await SELF.fetch("https://relay.test/relay", {
      headers: {
        upgrade: "websocket",
        authorization: `Bearer ${badToken}`,
      },
    });
    expect(bad.status).toBe(401);
    expect(bad.webSocket).toBeNull();
    expect(
      (await gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 }))
        .events,
    ).toEqual([]);
  });

  it("closes the live socket and rejects later valid auth after revoke", async () => {
    const gateway = await enrollGateway();
    const connected = await connectHermes(gateway.gatewayId, gateway.secret);
    connected.send({ type: "hello", platform: "relay", botId: "" });
    await connected.next();
    const closing = connected.closed();
    await gateway.stub.revoke(gateway.access);
    expect((await closing).code).toBe(4401);

    const laterToken = await hermesAuthToken(gateway.gatewayId, gateway.secret);
    const later = await SELF.fetch("https://relay.test/relay", {
      headers: {
        upgrade: "websocket",
        authorization: `Bearer ${laterToken}`,
      },
    });
    expect(later.status).toBe(401);
    expect(later.webSocket).toBeNull();
  });
});
