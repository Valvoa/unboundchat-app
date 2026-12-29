// SPDX-License-Identifier: MIT
import { runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { enrollGateway } from "./helpers";

describe("production control plane fundamentals", () => {
  it("rejects malformed app bearer credentials", async () => {
    const response = await SELF.fetch(
      "https://relay.test/v1/relay/enrollment-tokens",
      {
        method: "POST",
        headers: { authorization: "Bearer token with spaces" },
      },
    );
    expect(response.status).toBe(401);
  });

  it("bootstraps one usable root atomically across retries and races", async () => {
    const gateway = await enrollGateway();
    const ensure = () => SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/channels`,
      {
        method: "POST",
        headers: {
          authorization: `Bearer test-account:${gateway.accountId}`,
          "content-type": "application/json",
        },
        body: JSON.stringify({ ensureUsableRoot: true }),
      },
    );
    expect(await gateway.stub.listChannels(gateway.access)).toHaveLength(0);
    const responses = await Promise.all([ensure(), ensure(), ensure()]);
    expect(responses.map(response => response.status)).toEqual([201, 201, 201]);
    const roots = await Promise.all(responses.map(response => response.json()));
    expect(roots[1]).toEqual(roots[0]);
    expect(roots[2]).toEqual(roots[0]);
    expect(await gateway.stub.listChannels(gateway.access)).toHaveLength(1);
    const root = roots[0] as { channelId: string };
    await gateway.stub.patchChannel({ ...gateway.access, channelId: root.channelId, archived: true });
    const replacement = await ensure();
    expect(replacement.status).toBe(201);
    expect((await replacement.json() as { channelId: string }).channelId).not.toBe(root.channelId);
    const retry = await ensure();
    expect(retry.status).toBe(201);
    expect((await gateway.stub.listChannels(gateway.access)).filter(channel => !channel.archived)).toHaveLength(1);
  });

  it("never stores a message canary as plaintext", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "General",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const canary = "CONTROL_PLANE_PLAINTEXT_CANARY";
    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "canary-message",
      text: canary,
    });

    await runInDurableObject(gateway.stub, (_instance, state) => {
      for (const table of ["messages", "inbound_queue", "app_events"] as const) {
        const rows = state.storage.sql
          .exec<Record<string, SqlStorageValue>>(`SELECT * FROM ${table}`)
          .toArray();
        expect(JSON.stringify(rows)).not.toContain(canary);
      }
    });
  });

  it("has a durable device registration surface", async () => {
    const response = await SELF.fetch(
      "https://relay.test/v1/relay/gateways/gw-missing/devices",
      {
        method: "POST",
        headers: {
          authorization: "Bearer caller-identity",
          "content-type": "application/json",
        },
        body: JSON.stringify({
          deviceId: "11111111-1111-4111-8111-111111111111",
        }),
      },
    );
    expect(response.status).toBe(404);
    expect(response.headers.get("cache-control")).toBe("no-store");
  });

  it("rejects channel limit plus one", async () => {
    const gateway = await enrollGateway();
    for (let index = 0; index < 32; index += 1) {
      await gateway.stub.createChannel({
        ...gateway.access,
        displayName: `Channel ${index}`,
      });
    }
    let caught: unknown;
    try {
      await gateway.stub.createChannel({
        ...gateway.access,
        displayName: "Too many",
      });
    } catch (error) {
      caught = error;
    }
    expect(caught).toMatchObject({ message: "channel_quota_exceeded" });
  });
});
