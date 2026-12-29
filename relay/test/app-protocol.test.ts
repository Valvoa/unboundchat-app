// SPDX-License-Identifier: MIT
import { runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { enrollGateway } from "./helpers";
import { storeLegacyHermesHistory, fixtureClientIp } from "./stock-fixture";

function appFetch(
  accountId: string,
  path: string,
  init: RequestInit = {},
): Promise<Response> {
  const headers = new Headers(init.headers);
  headers.set("authorization", `Bearer test-account:${accountId}`);
  if (!headers.has("cf-connecting-ip")) headers.set("cf-connecting-ip", fixtureClientIp(accountId));
  if (init.body !== undefined) headers.set("content-type", "application/json");
  return SELF.fetch(`https://relay.test${path}`, {
    ...init,
    headers,
  });
}

interface RegisteredV2Device {
  protocolVersion: 2;
  deviceId: string;
  createdAt: number;
  deviceGeneration: string;
}

async function registerV2Device(
  accountId: string,
  gatewayId: string,
  deviceId: string,
): Promise<RegisteredV2Device> {
  const response = await appFetch(
    accountId,
    `/v1/relay/gateways/${gatewayId}/devices?protocolVersion=2`,
    { method: "POST", body: JSON.stringify({ deviceId }) },
  );
  expect(response.status).toBe(201);
  return response.json<RegisteredV2Device>();
}

function readV2Events(input: {
  accountId: string;
  gatewayId: string;
  deviceId: string;
  deviceGeneration: string;
  after?: number;
  limit?: number;
  accept?: string;
}): Promise<Response> {
  return appFetch(
    input.accountId,
    `/v1/relay/gateways/${input.gatewayId}/events` +
      `?protocolVersion=2` +
      (input.accept === undefined ? "" : `&accept=${input.accept}`) +
      `&deviceId=${input.deviceId}` +
      `&deviceGeneration=${input.deviceGeneration}` +
      `&after=${input.after ?? 0}&limit=${input.limit ?? 50}`,
  );
}

describe("app protocol v2", () => {
  it("discovers only the frozen v1 and v2 capabilities", async () => {
    const accountId = crypto.randomUUID();
    const v1 = await appFetch(accountId, "/v1/relay/protocol?maxVersion=1");
    expect(v1.status).toBe(200);
    expect(await v1.json()).toEqual({
      protocolVersion: 1,
      capabilities: [],
      actions: ["send_text"],
      eventTypes: ["message_created", "message_edited"],
    });

    for (const maximum of [2, 99]) {
      const v2 = await appFetch(
        accountId,
        `/v1/relay/protocol?maxVersion=${maximum}`,
      );
      expect(v2.status).toBe(200);
      expect(await v2.json()).toEqual({
        protocolVersion: 2,
        capabilities: [
          "typed_text_actions",
          "typed_text_events",
          "history_gaps",
        ],
        actions: ["send_text"],
        eventTypes: ["message_created", "message_edited"],
      });
    }

    const unauthenticated = await SELF.fetch(
      "https://relay.test/v1/relay/protocol?maxVersion=2",
    );
    expect(unauthenticated.status).toBe(401);
    for (const value of ["", "0", "-1", "1.5", "9007199254740992"]) {
      const suffix = value === "" ? "" : `?maxVersion=${value}`;
      const malformed = await appFetch(
        crypto.randomUUID(),
        `/v1/relay/protocol${suffix}`,
      );
      expect(malformed.status, value).toBe(422);
      expect(await malformed.json()).toEqual({ error: "invalid_request" });
    }
    for (const query of ["maxVersion=2&maxVersion=1", "maxVersion=2&extra=1"]) {
      const malformed = await appFetch(
        crypto.randomUUID(),
        `/v1/relay/protocol?${query}`,
      );
      expect(malformed.status).toBe(422);
    }
  });

  it("negotiates bounded capability offers without enabling unknown names", async () => {
    const accountId = crypto.randomUUID();
    const base = [
      "typed_text_actions",
      "typed_text_events",
      "history_gaps",
    ];
    for (const accept of [base.join(","), [...base, "future_media"].join(",")]) {
      const response = await appFetch(
        accountId,
        `/v1/relay/protocol?maxVersion=2&accept=${accept}`,
      );
      expect(response.status, accept).toBe(200);
      expect(await response.json()).toEqual({
        protocolVersion: 2,
        capabilities: base,
        actions: ["send_text"],
        eventTypes: ["message_created", "message_edited"],
      });
    }

    const optional = [
      "interactive_prompts",
      "live_stop",
      "long_text",
      "reaction_snapshots",
      "reply_references",
      "rich_text_events",
      "transient_status",
    ];
    const rich = await appFetch(
      accountId,
      `/v1/relay/protocol?maxVersion=2&accept=${[
        ...base,
        ...optional,
      ].join(",")}`,
    );
    expect(rich.status).toBe(200);
    expect(await rich.json()).toEqual({
      protocolVersion: 2,
      capabilities: [...base, ...optional],
      actions: ["send_text", "send_reply", "answer_prompt", "stop_run"],
      eventTypes: ["message_created", "message_edited"],
    });

    const legacy = await appFetch(
      accountId,
      "/v1/relay/protocol?maxVersion=1&accept=",
    );
    expect(legacy.status).toBe(200);
    expect(await legacy.json()).toEqual({
      protocolVersion: 1,
      capabilities: [],
      actions: ["send_text"],
      eventTypes: ["message_created", "message_edited"],
    });

    for (const accept of ["", "typed_text_actions,typed_text_events"]) {
      const response = await appFetch(
        accountId,
        `/v1/relay/protocol?maxVersion=2&accept=${accept}`,
      );
      expect(response.status, accept).toBe(406);
      expect(await response.json()).toEqual({
        error: "unsupported_capabilities",
      });
    }

    const invalidOffers = [
      "accept=typed_text_actions&accept=typed_text_events",
      "accept=typed_text_actions,typed_text_actions",
      "accept=Typed_text_actions",
      `accept=${Array.from({ length: 33 }, (_, index) => `feature_${index}`).join(",")}`,
      `accept=${"a".repeat(4_097)}`,
    ];
    for (const query of invalidOffers) {
      const response = await appFetch(
        accountId,
        `/v1/relay/protocol?maxVersion=2&${query}`,
      );
      expect(response.status, query).toBe(422);
      expect(await response.json()).toEqual({ error: "invalid_request" });
    }
    const invalidLegacy = await appFetch(
      accountId,
      "/v1/relay/protocol?maxVersion=1&accept=Future_media",
    );
    expect(invalidLegacy.status).toBe(422);
    expect(await invalidLegacy.json()).toEqual({ error: "invalid_request" });
  });

  it("rejects incomplete v2 offers before any route mutation", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Capability fence",
    });
    const deviceId = crypto.randomUUID();
    const registered = await registerV2Device(
      accountId,
      gateway.gatewayId,
      deviceId,
    );
    const event = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "capability-fence-event",
      text: "must remain unacknowledged",
    });
    const incomplete = "typed_text_actions,typed_text_events";
    const routes: Array<[string, string, Record<string, unknown> | undefined]> = [
      [
        "POST",
        `/v1/relay/gateways/${gateway.gatewayId}/actions` +
          `?protocolVersion=2&accept=${incomplete}`,
        {
          type: "send_text",
          channelId: channel.channelId,
          clientMessageId: "blocked-by-capabilities",
          text: "must not queue",
        },
      ],
      [
        "POST",
        `/v1/relay/gateways/${gateway.gatewayId}/devices` +
          `?protocolVersion=2&accept=${incomplete}`,
        { deviceId: crypto.randomUUID() },
      ],
      [
        "GET",
        `/v1/relay/gateways/${gateway.gatewayId}/events` +
          `?protocolVersion=2&accept=${incomplete}&deviceId=${deviceId}` +
          `&deviceGeneration=${registered.deviceGeneration}&after=0&limit=50`,
        undefined,
      ],
      [
        "POST",
        `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/ack` +
          `?protocolVersion=2&accept=${incomplete}` +
          `&deviceGeneration=${registered.deviceGeneration}`,
        { throughCursor: event.sequence },
      ],
    ];
    for (const [method, path, body] of routes) {
      const response = await appFetch(accountId, path, {
        method,
        body: body === undefined ? undefined : JSON.stringify(body),
      });
      expect(response.status, `${method} ${path}`).toBe(406);
      expect(await response.json()).toEqual({
        error: "unsupported_capabilities",
      });
    }
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM inbound_queue",
          )
          .one().count,
      ).toBe(1);
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM devices")
          .one().count,
      ).toBe(1);
      expect(
        state.storage.sql
          .exec<{ acknowledged: number }>(
            `SELECT acknowledged FROM event_recipients
             WHERE event_sequence = ? AND device_id = ?`,
            event.sequence,
            deviceId,
          )
          .one().acknowledged,
      ).toBe(0);
    });
  });

  it("validates the capability intersection again inside the gateway", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const registered = await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId,
    });
    let failure: unknown;
    try {
      await gateway.stub.readEventsV2({
        ...gateway.access,
        deviceId,
        deviceGeneration: registered.deviceGeneration,
        afterCursor: 0,
        acceptedCapabilities: ["typed_text_actions", "typed_text_events"],
      });
    } catch (error) {
      failure = error;
    }
    expect(failure).toMatchObject({ message: "invalid_capabilities" });
  });

  it("keeps registration, events, sends, and ACKs exact v1 by default", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    const registered = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/devices?accept=BAD&accept=BAD`,
      { method: "POST", body: JSON.stringify({ deviceId }) },
    );
    expect(await registered.json()).toEqual({
      deviceId,
      createdAt: expect.any(Number),
    });
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Exact v1",
    });
    const sent = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/messages`,
      {
        method: "POST",
        body: JSON.stringify({
          channelId: channel.channelId,
          clientMessageId: "exact-v1-message",
          text: "v1 stays unchanged",
        }),
      },
    );
    const submission = await sent.json<Record<string, unknown>>();
    expect(Object.keys(submission).sort()).toEqual([
      "bufferId",
      "channelId",
      "eventId",
      "gatewayId",
      "messageId",
      "sequence",
    ]);
    const events = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/events` +
        `?deviceId=${deviceId}&after=0&limit=10&accept=BAD&accept=BAD`,
    );
    const page = await events.json<{
      events: Array<Record<string, unknown>>;
      nextCursor: number;
    }>();
    expect(Object.keys(page).sort()).toEqual(["events", "nextCursor"]);
    expect(Object.keys(page.events[0] ?? {}).sort()).toEqual([
      "channelId",
      "content",
      "createdAt",
      "direction",
      "eventId",
      "gatewayId",
      "messageId",
      "sequence",
      "type",
    ]);
    const acknowledged = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/ack` +
        "?accept=BAD&accept=BAD",
      {
        method: "POST",
        body: JSON.stringify({ throughCursor: submission.sequence }),
      },
    );
    expect(await acknowledged.json()).toEqual({
      throughCursor: submission.sequence,
    });
  });

  it("recognizes v3 and rejects unknown route protocol versions", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const response = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/events?protocolVersion=4`,
    );
    expect(response.status).toBe(406);
    expect(await response.json()).toEqual({
      error: "unsupported_protocol_version",
    });
    const recognized=await appFetch(accountId,`/v1/relay/gateways/${gateway.gatewayId}/events?protocolVersion=3`);
    expect(recognized.status).toBe(406);
    expect(await recognized.json()).toEqual({error:"unsupported_capabilities"});
    const repeated = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/events` +
        "?protocolVersion=2&protocolVersion=1",
    );
    expect(repeated.status).toBe(406);
  });

  it("accepts only typed send_text actions and keeps their identity stable", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Typed actions",
    });
    const reviewDeviceId = crypto.randomUUID();
    await registerV2Device(accountId, gateway.gatewayId, reviewDeviceId);
    const path =
      `/v1/relay/gateways/${gateway.gatewayId}/actions?protocolVersion=2`;
    const action = {
      type: "send_text",
      channelId: channel.channelId,
      clientMessageId: "typed-stable-id",
      text: "typed text",
    };
    const first = await appFetch(accountId, path, {
      method: "POST",
      body: JSON.stringify(action),
    });
    expect(first.status).toBe(201);
    const accepted = await first.json<Record<string, unknown>>();
    expect(accepted).toMatchObject({
      protocolVersion: 2,
      type: "message_accepted",
      gatewayId: gateway.gatewayId,
      channelId: channel.channelId,
      messageId: action.clientMessageId,
    });
    const repeated = await appFetch(accountId, path, {
      method: "POST",
      body: JSON.stringify(action),
    });
    expect(await repeated.json()).toEqual(accepted);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM inbound_queue")
          .one().count,
      ).toBe(1);
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM app_events")
          .one().count,
      ).toBe(1);
    });
  });

  it("fails closed before unsupported actions can create work", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Closed actions",
    });
    const root = `/v1/relay/gateways/${gateway.gatewayId}/actions`;
    for (const version of ["", "?protocolVersion=1", "?protocolVersion=3"]) {
      const response = await appFetch(accountId, `${root}${version}`, {
        method: "POST",
        body: JSON.stringify({
          type: "send_text",
          channelId: channel.channelId,
          clientMessageId: "must-not-send",
          text: "blocked",
        }),
      });
      expect(response.status).toBe(406);
    }
    for (const body of [
      { type: "delete_message" },
      {
        type: "send_text",
        channelId: channel.channelId,
        clientMessageId: "extra-field",
        text: "blocked",
        media: "not-built",
      },
    ]) {
      const response = await appFetch(accountId, `${root}?protocolVersion=2`, {
        method: "POST",
        body: JSON.stringify(body),
      });
      expect(response.status).toBe(422);
      expect(await response.json()).toEqual({
        error: body.type === "send_text" ? "invalid_request" : "unsupported_action",
      });
    }
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM inbound_queue")
          .one().count,
      ).toBe(0);
    });
  });

  it("keeps a live device generation and rotates it after revoke or expiry", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    const first = await registerV2Device(accountId, gateway.gatewayId, deviceId);
    expect(first).toEqual({
      protocolVersion: 2,
      deviceId,
      createdAt: expect.any(Number),
      deviceGeneration: expect.any(String),
    });
    expect(await registerV2Device(accountId, gateway.gatewayId, deviceId)).toEqual(
      first,
    );
    const revoked = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}`,
      { method: "DELETE" },
    );
    expect(revoked.status).toBe(204);
    const afterRevoke = await registerV2Device(
      accountId,
      gateway.gatewayId,
      deviceId,
    );
    expect(afterRevoke.deviceGeneration).not.toBe(first.deviceGeneration);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE devices SET expires_at = 0 WHERE device_id = ?",
        deviceId,
      );
    });
    const afterExpiry = await registerV2Device(
      accountId,
      gateway.gatewayId,
      deviceId,
    );
    expect(afterExpiry.deviceGeneration).not.toBe(afterRevoke.deviceGeneration);
  });

  it("returns an exact empty page for a truly empty gateway", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    const device = await registerV2Device(accountId, gateway.gatewayId, deviceId);
    const response = await readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId,
      deviceGeneration: device.deviceGeneration,
    });
    expect(await response.json()).toEqual({
      protocolVersion: 2,
      kind: "empty",
      deviceGeneration: device.deviceGeneration,
      events: [],
      nextCursor: 0,
    });
    const withUnknown = await readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      accept:
        "typed_text_actions,typed_text_events,history_gaps,future_media",
    });
    expect(await withUnknown.json()).toEqual({
      protocolVersion: 2,
      kind: "empty",
      deviceGeneration: device.deviceGeneration,
      events: [],
      nextCursor: 0,
    });
  });

  it("reports deleted retained history as an explicit gap", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "History gap",
    });
    const submitted = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "deleted-history",
      text: "gone but counted",
    });
    const deviceGeneration = await runInDurableObject(
      gateway.stub,
      (_instance, state) => {
        const generation = state.storage.sql
          .exec<{ device_generation: string }>(
            "SELECT device_generation FROM devices WHERE device_id = ?",
            deviceId,
          )
          .one().device_generation;
        state.storage.sql.exec("DELETE FROM push_dispatches");
        state.storage.sql.exec("DELETE FROM push_deliveries");
        state.storage.sql.exec("DELETE FROM event_recipients");
        state.storage.sql.exec("DELETE FROM app_events");
        return generation;
      },
    );

    const response = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/events` +
        `?protocolVersion=2&deviceId=${deviceId}` +
        `&deviceGeneration=${deviceGeneration}&after=0&limit=10`,
    );

    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      protocolVersion: 2,
      kind: "gap",
      deviceGeneration,
      events: [],
      gap: {
        fromExclusive: 0,
        throughCursor: submitted.sequence,
        reason: "history_unavailable",
      },
      nextCursor: submitted.sequence,
    });
  });

  it("gives pre-device backlog only to the first registered device", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "First-device backlog",
    });
    const submitted = await storeLegacyHermesHistory(gateway, {
      channelId: channel.channelId,
      clientMessageId: "before-any-device",
      text: "first device only",
    });
    const firstId = crypto.randomUUID();
    const first = await registerV2Device(accountId, gateway.gatewayId, firstId);
    const firstPage = await readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId: firstId,
      deviceGeneration: first.deviceGeneration,
    });
    const firstBody = await firstPage.json<{
      kind: string;
      events: Array<Record<string, unknown>>;
    }>();
    expect(firstBody.kind).toBe("events");
    expect(firstBody.events).toEqual([
      expect.objectContaining({
        sequence: submitted.sequence,
        content: "first device only",
        metadata: { version: 1, contentKind: "text", textFormat: "plain" },
      }),
    ]);

    const laterId = crypto.randomUUID();
    const later = await registerV2Device(accountId, gateway.gatewayId, laterId);
    const laterPage = await readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId: laterId,
      deviceGeneration: later.deviceGeneration,
    });
    expect(await laterPage.json()).toMatchObject({
      kind: "gap",
      events: [],
      gap: { fromExclusive: 0, throughCursor: submitted.sequence },
      nextCursor: submitted.sequence,
    });
  });

  it("stops before a middle gap and obeys the event limit", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    const retainingId = crypto.randomUUID();
    const device = await registerV2Device(accountId, gateway.gatewayId, deviceId);
    await registerV2Device(accountId, gateway.gatewayId, retainingId);
    const kept = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Kept",
    });
    const deleted = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Deleted",
    });
    const sequences: number[] = [];
    for (const [channelId, id] of [
      [kept.channelId, "kept-one"],
      [deleted.channelId, "deleted-two"],
      [kept.channelId, "kept-three"],
      [kept.channelId, "kept-four"],
    ] as const) {
      sequences.push(
        (await gateway.stub.submitUserMessage({
          ...gateway.access,
          channelId,
          clientMessageId: id,
          text: id,
        })).sequence,
      );
    }
    expect(await gateway.stub.deleteChannel({
      ...gateway.access,
      channelId: deleted.channelId,
    })).toBe(true);

    const prefix = await readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      limit: 10,
    });
    expect(await prefix.json()).toMatchObject({
      kind: "events",
      events: [{ sequence: sequences[0] }],
      nextCursor: sequences[0],
    });
    const gap = await readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      after: sequences[0],
      limit: 10,
    });
    expect(await gap.json()).toMatchObject({
      kind: "gap",
      events: [],
      gap: {
        fromExclusive: sequences[0],
        throughCursor: sequences[1],
        reason: "history_unavailable",
      },
      nextCursor: sequences[1],
    });
    const limited = await readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      after: sequences[1],
      limit: 1,
    });
    expect(await limited.json()).toMatchObject({
      kind: "events",
      events: [{ sequence: sequences[2] }],
      nextCursor: sequences[2],
    });
  });

  it("turns acknowledged retained history into a generic leading gap", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    const otherId = crypto.randomUUID();
    const device = await registerV2Device(accountId, gateway.gatewayId, deviceId);
    await registerV2Device(accountId, gateway.gatewayId, otherId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Ack gap",
    });
    const submitted = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "acked-history",
      text: "already received",
    });
    const acknowledged = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/ack` +
        `?protocolVersion=2&deviceGeneration=${device.deviceGeneration}`,
      {
        method: "POST",
        body: JSON.stringify({ throughCursor: submitted.sequence }),
      },
    );
    expect(await acknowledged.json()).toEqual({
      protocolVersion: 2,
      throughCursor: submitted.sequence,
      deviceGeneration: device.deviceGeneration,
    });
    const page = await readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId,
      deviceGeneration: device.deviceGeneration,
    });
    expect(await page.json()).toMatchObject({
      kind: "gap",
      gap: { fromExclusive: 0, throughCursor: submitted.sequence },
    });
  });

  it("returns the requested v2 cursor for an older no-op ACK", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Older ACK receipt",
    });
    const earlier = await storeLegacyHermesHistory(gateway, {
      channelId: channel.channelId,
      clientMessageId: "older-ack-one",
      text: "one",
    });
    const later = await storeLegacyHermesHistory(gateway, {
      channelId: channel.channelId,
      clientMessageId: "older-ack-two",
      text: "two",
    });
    const deviceId = crypto.randomUUID();
    const device = await registerV2Device(accountId, gateway.gatewayId, deviceId);
    const path =
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/ack`;
    const acknowledge = (throughCursor: number, version = 2) =>
      appFetch(
        accountId,
        `${path}${version === 2
          ? `?protocolVersion=2&deviceGeneration=${device.deviceGeneration}`
          : ""}`,
        {
          method: "POST",
          body: JSON.stringify({ throughCursor }),
        },
      );

    const latest = await acknowledge(later.sequence);
    expect(latest.status).toBe(200);
    expect(await latest.json()).toEqual({
      protocolVersion: 2,
      throughCursor: later.sequence,
      deviceGeneration: device.deviceGeneration,
    });

    const older = await acknowledge(earlier.sequence);
    expect(older.status).toBe(200);
    expect(await older.json()).toEqual({
      protocolVersion: 2,
      throughCursor: earlier.sequence,
      deviceGeneration: device.deviceGeneration,
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ last_ack_cursor: number }>(
            "SELECT last_ack_cursor FROM devices WHERE device_id = ?",
            deviceId,
          )
          .one().last_ack_cursor,
      ).toBe(later.sequence);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM event_recipients",
          )
          .one().count,
      ).toBe(0);
    });

    const repeated = await acknowledge(earlier.sequence);
    expect(repeated.status).toBe(200);
    expect(await repeated.json()).toEqual({
      protocolVersion: 2,
      throughCursor: earlier.sequence,
      deviceGeneration: device.deviceGeneration,
    });
    const legacy = await acknowledge(earlier.sequence, 1);
    expect(legacy.status).toBe(200);
    expect(await legacy.json()).toEqual({ throughCursor: later.sequence });
  });

  it("rejects a cursor ahead of durable history", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    const device = await registerV2Device(accountId, gateway.gatewayId, deviceId);
    const response = await readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      after: 1,
    });
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "cursor_ahead" });
  });

  it("rejects another or replaced device generation without leaking it", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    const otherId = crypto.randomUUID();
    const first = await registerV2Device(accountId, gateway.gatewayId, deviceId);
    const other = await registerV2Device(accountId, gateway.gatewayId, otherId);
    for (const wrongGeneration of [other.deviceGeneration, crypto.randomUUID()]) {
      const response = await readV2Events({
        accountId,
        gatewayId: gateway.gatewayId,
        deviceId,
        deviceGeneration: wrongGeneration,
        after: 1,
      });
      expect(response.status).toBe(409);
      const error = await response.json();
      expect(error).toEqual({
        error: "device_generation_mismatch",
      });
      expect(JSON.stringify(error)).not.toContain(first.deviceGeneration);
    }
    await gateway.stub.deleteDevice({ ...gateway.access, deviceId });
    await registerV2Device(accountId, gateway.gatewayId, deviceId);
    const replaced = await readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId,
      deviceGeneration: first.deviceGeneration,
    });
    expect(replaced.status).toBe(409);

    await gateway.stub.deleteDevice({ ...gateway.access, deviceId });
    const revoked = await readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId,
      deviceGeneration: first.deviceGeneration,
      after: 1,
    });
    expect(revoked.status).toBe(404);
    expect(await revoked.json()).toEqual({ error: "not_found" });

    const absent = await readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId: crypto.randomUUID(),
      deviceGeneration: crypto.randomUUID(),
      after: 1,
    });
    expect(absent.status).toBe(404);
    expect(await absent.json()).toEqual({ error: "not_found" });
  });

  it("rechecks device generation after event decryption before publishing", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    const device = await registerV2Device(accountId, gateway.gatewayId, deviceId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Generation decrypt fence",
    });
    const event = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "generation-decrypt-fence",
      text: "must not publish to the old generation",
    });

    await gateway.stub.testArmCryptoBarrier("decrypt");
    const pending = readV2Events({
      accountId,
      gatewayId: gateway.gatewayId,
      deviceId,
      deviceGeneration: device.deviceGeneration,
    });
    await gateway.stub.testWaitForCryptoBarrier();
    const replacementGeneration = crypto.randomUUID();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE devices SET device_generation = ? WHERE device_id = ?",
        replacementGeneration,
        deviceId,
      );
    });
    await gateway.stub.testReleaseCryptoBarrier();

    const response = await pending;
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({
      error: "device_generation_mismatch",
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ acknowledged: number }>(
            `SELECT acknowledged FROM event_recipients
             WHERE event_sequence = ? AND device_id = ?`,
            event.sequence,
            deviceId,
          )
          .one().acknowledged,
      ).toBe(0);
    });
  });

  it("fences v2 ACK before mutation and rejects a gap endpoint", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const firstId = crypto.randomUUID();
    const first = await registerV2Device(accountId, gateway.gatewayId, firstId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "ACK fence",
    });
    const event = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "ack-fence-event",
      text: "owned by first only",
    });
    const laterId = crypto.randomUUID();
    const later = await registerV2Device(accountId, gateway.gatewayId, laterId);
    const path =
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${firstId}/ack`;
    const stale = await appFetch(
      accountId,
      `${path}?protocolVersion=2&deviceGeneration=${later.deviceGeneration}`,
      { method: "POST", body: JSON.stringify({ throughCursor: event.sequence }) },
    );
    expect(stale.status).toBe(409);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ acknowledged: number }>(
            `SELECT acknowledged FROM event_recipients
             WHERE event_sequence = ? AND device_id = ?`,
            event.sequence,
            firstId,
          )
          .one().acknowledged,
      ).toBe(0);
    });
    const gapAck = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${laterId}/ack` +
        `?protocolVersion=2&deviceGeneration=${later.deviceGeneration}`,
      { method: "POST", body: JSON.stringify({ throughCursor: event.sequence }) },
    );
    expect(gapAck.status).toBe(404);
    const valid = await appFetch(
      accountId,
      `${path}?protocolVersion=2&deviceGeneration=${first.deviceGeneration}`,
      { method: "POST", body: JSON.stringify({ throughCursor: event.sequence }) },
    );
    expect(valid.status).toBe(200);
  });
});
