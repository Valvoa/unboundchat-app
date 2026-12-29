// SPDX-License-Identifier: MIT
import {
  env,
  listDurableObjectIds,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { enrollGateway, hermesAuthToken, SocketDriver } from "./helpers";
import { fixtureClientIp } from "./stock-fixture";

function bearerFor(accountId: string): string {
  return `Bearer test-account:${accountId}`;
}

function appFetch(
  accountId: string,
  path: string,
  init: RequestInit = {},
): Promise<Response> {
  const headers = new Headers(init.headers);
  headers.set("authorization", bearerFor(accountId));
  if (!headers.has("cf-connecting-ip")) headers.set("cf-connecting-ip", fixtureClientIp(accountId));
  if (init.body !== undefined && !headers.has("content-type")) {
    headers.set("content-type", "application/json");
  }
  return SELF.fetch(`https://relay.test${path}`, { ...init, headers });
}

function zeroByteStreamRequest(
  accountId: string,
  path: string,
  method: "POST" | "DELETE",
): Request {
  return streamedAppRequest(accountId, path, method, [new Uint8Array(0)]);
}

function streamedAppRequest(
  accountId: string,
  path: string,
  method: "POST" | "DELETE",
  chunks: Uint8Array[],
  extraHeaders: HeadersInit = {},
): Request {
  const body = new ReadableStream<Uint8Array>({
    start(controller) {
      for (const chunk of chunks) controller.enqueue(chunk);
      controller.close();
    },
  });
  const headers = new Headers(extraHeaders);
  headers.set("authorization", bearerFor(accountId));
  const request = new Request(`https://relay.test${path}`, {
    method,
    headers,
    body,
  });
  expect(request.body).not.toBeNull();
  return request;
}

describe("production app API", () => {
  it("does not allocate a gateway object for a shaped fake Hermes token", async () => {
    const before = await listDurableObjectIds(env.GATEWAY_RELAY);
    const beforeDirectory = await listDurableObjectIds(env.GATEWAY_DIRECTORY);
    const token = await hermesAuthToken("gw-shaped-but-missing", "unused-secret");
    const response = await SELF.fetch("https://relay.test/relay", {
      headers: { upgrade: "websocket", authorization: `Bearer ${token}` },
    });
    expect(response.status).toBe(401);
    expect(await listDurableObjectIds(env.GATEWAY_RELAY)).toHaveLength(before.length);
    expect(await listDurableObjectIds(env.GATEWAY_DIRECTORY)).toHaveLength(
      beforeDirectory.length + 1,
    );
    await runInDurableObject(
      env.GATEWAY_DIRECTORY.getByName("gw-shaped-but-missing"),
      async (_instance, state) => {
        expect(await state.storage.list()).toEqual(new Map());
        expect(
          state.storage.sql
            .exec<{ name: string }>(
              "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE '_cf_%'",
            )
            .toArray(),
        ).toEqual([]);
      },
    );

    const appProbe = await appFetch(
      crypto.randomUUID(),
      "/v1/relay/gateways/gw-shaped-but-missing",
    );
    expect(appProbe.status).toBe(404);
    expect(await listDurableObjectIds(env.GATEWAY_RELAY)).toHaveLength(before.length);
    expect(await listDurableObjectIds(env.GATEWAY_DIRECTORY)).toHaveLength(
      beforeDirectory.length + 1,
    );

    const missingDelete = await appFetch(
      crypto.randomUUID(),
      "/v1/relay/gateways/gw-shaped-but-missing",
      { method: "DELETE" },
    );
    expect(missingDelete.status).toBe(204);
    expect(await listDurableObjectIds(env.GATEWAY_RELAY)).toHaveLength(before.length);
  });

  it("returns 404 for every production stock-harness route", async () => {
    for (const path of [
      "/__stock/health",
      "/__stock/seed",
      "/__stock/channel",
      "/__stock/inbound",
      "/__stock/events",
    ]) {
      const response = await SELF.fetch(`https://relay.test${path}`, {
        method: path.endsWith("health") || path.endsWith("events") ? "GET" : "POST",
      });
      expect(response.status).toBe(404);
    }
  });

  it("never exposes the private media path through the public worker", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, (instance) => {
      Reflect.set(instance, "testForgedInternalMediaGets", 0);
      instance.testSetMediaBucket({
        async get() {
          const calls = Reflect.get(instance, "testForgedInternalMediaGets");
          Reflect.set(
            instance,
            "testForgedInternalMediaGets",
            typeof calls === "number" ? calls + 1 : 1,
          );
          return null;
        },
      } as unknown as R2Bucket);
    });
    const response = await SELF.fetch(
      `https://relay.test/v1/media-internal/${crypto.randomUUID()}/${crypto.randomUUID()}`,
      {
        headers: {
          authorization: bearerFor(gateway.accountId),
          "x-unbound-account-id": gateway.accountId,
          "x-unbound-account-generation": gateway.access.accountGeneration,
          "x-unbound-gateway-id": gateway.gatewayId,
          "x-unbound-gateway-generation": gateway.access.gatewayGeneration,
          "x-unbound-relay-internal-expires": String(
            Math.floor(Date.now() / 1_000) + 30,
          ),
          "x-unbound-relay-internal-proof": "forged",
        },
      },
    );
    expect(response.status).toBe(404);
    expect(await runInDurableObject(gateway.stub, (instance) =>
      Reflect.get(instance, "testForgedInternalMediaGets"))).toBe(0);
  });

  it("ignores account headers and rejects account fields in the body", async () => {
    const accountA = crypto.randomUUID();
    const accountB = crypto.randomUUID();
    const spoofedHeader = await SELF.fetch(
      "https://relay.test/v1/relay/enrollment-tokens",
      {
        method: "POST",
        headers: {
          authorization: bearerFor(accountA),
          "content-type": "application/json",
          "x-unbound-account-id": accountB,
        },
        body: "{}",
      },
    );
    expect(spoofedHeader.status).toBe(201);
    expect(await env.RELAY_ACCOUNT.getByName(accountA).inspect(accountA)).toMatchObject({
      pending: 1,
    });
    expect(await env.RELAY_ACCOUNT.getByName(accountB).inspect(accountB)).toMatchObject({
      pending: 0,
      gateways: 0,
    });

    const spoofedBody = await appFetch(accountA, "/v1/relay/enrollment-tokens", {
      method: "POST",
      body: JSON.stringify({ accountId: accountB }),
    });
    expect(spoofedBody.status).toBe(422);
    expect(await env.RELAY_ACCOUNT.getByName(accountA).inspect(accountA)).toMatchObject({
      pending: 1,
    });
  });

  it("accepts non-null zero-byte streams on optional-empty routes", async () => {
    const accountId = crypto.randomUUID();
    const issued = await SELF.fetch(
      zeroByteStreamRequest(
        accountId,
        "/v1/relay/enrollment-tokens",
        "POST",
      ),
    );
    expect(issued.status).toBe(201);
    expect(Object.keys(await issued.json()).sort()).toEqual([
      "enrollmentToken",
      "expiresAt",
    ].sort());

    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const path =
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/push-token`;
    const removed = await SELF.fetch(
      zeroByteStreamRequest(accountId, path, "DELETE"),
    );
    expect(removed.status).toBe(204);
  });

  it("keeps null and JSON-object bodies valid on optional-empty routes", async () => {
    const accountId = crypto.randomUUID();
    for (const body of [undefined, "{}"]) {
      const request = new Request(
        "https://relay.test/v1/relay/enrollment-tokens",
        {
          method: "POST",
          headers: {
            authorization: bearerFor(accountId),
            ...(body === undefined ? {} : { "content-type": "application/json" }),
          },
          body,
        },
      );
      expect(request.body === null).toBe(body === undefined);
      const response = await SELF.fetch(request);
      expect(response.status).toBe(201);
      expect(Object.keys(await response.json()).sort()).toEqual([
        "enrollmentToken",
        "expiresAt",
      ].sort());
    }

    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const path =
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/push-token`;
    for (const body of [undefined, "{}"]) {
      const response = await appFetch(accountId, path, {
        method: "DELETE",
        body,
      });
      expect(response.status).toBe(204);
    }
  });

  it("strictly validates optional-empty bodies on both app routes", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const pushPath =
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/push-token`;
    const encode = (value: string): Uint8Array => new TextEncoder().encode(value);
    const cases: Array<{
      name: string;
      chunks: Uint8Array[];
      headers?: HeadersInit;
      status: number;
      code: string;
    }> = [
      {
        name: "malformed JSON",
        chunks: [encode("{")],
        headers: { "content-type": "application/json" },
        status: 400,
        code: "invalid_request",
      },
      {
        name: "invalid UTF-8",
        chunks: [new Uint8Array([0xc3, 0x28])],
        headers: { "content-type": "application/json; charset=utf-8" },
        status: 400,
        code: "invalid_request",
      },
      ...["[]", "1", "null"].map((value) => ({
        name: `non-object ${value}`,
        chunks: [encode(value)],
        headers: { "content-type": "application/json" },
        status: 400,
        code: "invalid_request",
      })),
      {
        name: "extra key",
        chunks: [encode('{"extra":true}')],
        headers: { "content-type": "application/json" },
        status: 422,
        code: "invalid_request",
      },
      {
        name: "missing media type",
        chunks: [encode("{}")],
        status: 415,
        code: "unsupported_media_type",
      },
      {
        name: "wrong media type",
        chunks: [encode("{}")],
        headers: { "content-type": "application/octet-stream" },
        status: 415,
        code: "unsupported_media_type",
      },
      {
        name: "actual body too large",
        chunks: [new Uint8Array(64 * 1024), new Uint8Array(1)],
        headers: { "content-type": "application/json" },
        status: 413,
        code: "body_too_large",
      },
      {
        name: "declared body too large",
        chunks: [new Uint8Array(0)],
        headers: { "content-length": String(64 * 1024 + 1) },
        status: 413,
        code: "body_too_large",
      },
      {
        name: "zero declaration hiding bytes",
        chunks: [encode("{}")],
        headers: {
          "content-type": "application/json",
          "content-length": "0",
        },
        status: 400,
        code: "invalid_request",
      },
      {
        name: "nonzero declaration hiding emptiness",
        chunks: [new Uint8Array(0)],
        headers: { "content-length": "1" },
        status: 400,
        code: "invalid_request",
      },
    ];

    for (const testCase of cases) {
      for (const [path, method] of [
        ["/v1/relay/enrollment-tokens", "POST"],
        [pushPath, "DELETE"],
      ] as const) {
        const response = await SELF.fetch(
          streamedAppRequest(
            accountId,
            path,
            method,
            testCase.chunks,
            testCase.headers,
          ),
        );
        expect(response.status, `${testCase.name} ${path}`).toBe(
          testCase.status,
        );
        expect(await response.json()).toEqual({ error: testCase.code });
      }
    }

    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Required body",
    });
    expect(channel.channelId).toBeTruthy();
    const requiredPath =
      `/v1/relay/gateways/${gateway.gatewayId}/channels`;
    const emptyRequired = await SELF.fetch(
      streamedAppRequest(accountId, requiredPath, "POST", [new Uint8Array(0)]),
    );
    expect(emptyRequired.status).toBe(415);
    expect(await emptyRequired.json()).toEqual({
      error: "unsupported_media_type",
    });
    const typedEmptyRequired = await SELF.fetch(
      streamedAppRequest(
        accountId,
        requiredPath,
        "POST",
        [new Uint8Array(0)],
        { "content-type": "application/json" },
      ),
    );
    expect(typedEmptyRequired.status).toBe(400);
    expect(await typedEmptyRequired.json()).toEqual({
      error: "invalid_request",
    });
  });

  it("hides one tenant's whole gateway surface from another tenant", async () => {
    const ownerId = crypto.randomUUID();
    const strangerId = crypto.randomUUID();
    const gateway = await enrollGateway(ownerId);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Private",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });

    const cases: Array<[string, string, unknown?]> = [
      ["GET", `/v1/relay/gateways/${gateway.gatewayId}`],
      ["DELETE", `/v1/relay/gateways/${gateway.gatewayId}`],
      ["GET", `/v1/relay/gateways/${gateway.gatewayId}/channels`],
      ["POST", `/v1/relay/gateways/${gateway.gatewayId}/channels`, { displayName: "Stolen" }],
      [
        "PATCH",
        `/v1/relay/gateways/${gateway.gatewayId}/channels/${channel.channelId}`,
        { displayName: "Stolen" },
      ],
      [
        "DELETE",
        `/v1/relay/gateways/${gateway.gatewayId}/channels/${channel.channelId}`,
      ],
      [
        "POST",
        `/v1/relay/gateways/${gateway.gatewayId}/messages`,
        { channelId: channel.channelId, clientMessageId: "stolen", text: "no" },
      ],
      [
        "GET",
        `/v1/relay/gateways/${gateway.gatewayId}/events?deviceId=${deviceId}`,
      ],
      [
        "GET",
        `/v1/relay/gateways/${gateway.gatewayId}/live?deviceId=${deviceId}`,
      ],
      [
        "POST",
        `/v1/relay/gateways/${gateway.gatewayId}/devices`,
        { deviceId: crypto.randomUUID() },
      ],
      [
        "DELETE",
        `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}`,
      ],
      [
        "PUT",
        `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/push-token`,
        { provider: "fcm", token: "foreign-private-token" },
      ],
      [
        "DELETE",
        `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/push-token`,
      ],
      [
        "POST",
        `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/ack`,
        { throughCursor: 1 },
      ],
    ];
    for (const [method, path, body] of cases) {
      const response = await appFetch(strangerId, path, {
        method,
        body: body === undefined ? undefined : JSON.stringify(body),
        headers: path.includes("/live?") ? { upgrade: "websocket" } : undefined,
      });
      const expectedStatus =
        method === "DELETE" &&
        path === `/v1/relay/gateways/${gateway.gatewayId}`
          ? 204
          : 404;
      expect(response.status, `${method} ${path}`).toBe(expectedStatus);
    }
    expect(await gateway.stub.getChannel(gateway.access, channel.channelId)).toMatchObject({
      displayName: "Private",
    });
  });

  it("serves status and full channel lifecycle with one active home", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const reviewDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: reviewDeviceId });
    const firstResponse = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/channels`,
      { method: "POST", body: JSON.stringify({ displayName: "General" }) },
    );
    expect(firstResponse.status).toBe(201);
    const first = await firstResponse.json<{
      channelId: string;
      home: boolean;
      archived: boolean;
    }>();
    expect(first).toMatchObject({ home: true, archived: false });
    const secondResponse = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/channels`,
      { method: "POST", body: JSON.stringify({ displayName: "News" }) },
    );
    const second = await secondResponse.json<{ channelId: string; home: boolean }>();
    expect(second.home).toBe(false);

    const madeHome = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/channels/${second.channelId}`,
      { method: "PATCH", body: JSON.stringify({ displayName: "Updates", home: true }) },
    );
    expect(await madeHome.json()).toMatchObject({ displayName: "Updates", home: true });
    const archived = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/channels/${second.channelId}`,
      { method: "PATCH", body: JSON.stringify({ archived: true }) },
    );
    expect(await archived.json()).toMatchObject({ archived: true, home: false });
    const blockedSend = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/messages`,
      {
        method: "POST",
        body: JSON.stringify({
          channelId: second.channelId,
          clientMessageId: "blocked",
          text: "must not queue",
        }),
      },
    );
    expect(blockedSend.status).toBe(409);

    const listed = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/channels`,
    );
    const channels = (await listed.json<{ channels: Array<{ home: boolean }> }>()).channels;
    expect(channels.filter((channel) => channel.home)).toHaveLength(1);
    const deleted = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/channels/${second.channelId}`,
      { method: "DELETE" },
    );
    expect(deleted.status).toBe(204);
    const status = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}`,
    );
    expect(await status.json()).toMatchObject({
      gatewayId: gateway.gatewayId,
      state: "active",
      channelCount: 1,
    });
    const directory = await appFetch(accountId, "/v1/relay/gateways");
    expect(await directory.json()).toMatchObject({
      gateways: [{ gatewayId: gateway.gatewayId, channelCount: 1 }],
    });
  });

  it("registers a device, sends, catches up, streams, acks, and revokes", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const channelResponse = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/channels`,
      { method: "POST", body: JSON.stringify({ displayName: "Live" }) },
    );
    const channel = await channelResponse.json<{ channelId: string }>();
    const deviceId = crypto.randomUUID();
    const registered = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/devices`,
      { method: "POST", body: JSON.stringify({ deviceId }) },
    );
    expect(registered.status).toBe(201);
    const liveResponse = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/live?deviceId=${deviceId}`,
      { headers: { upgrade: "websocket" } },
    );
    expect(liveResponse.status).toBe(101);
    if (liveResponse.webSocket === null) throw new Error("live_socket_missing");
    liveResponse.webSocket.accept();
    const live = new SocketDriver(liveResponse.webSocket);

    const sent = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/messages`,
      {
        method: "POST",
        body: JSON.stringify({
          channelId: channel.channelId,
          clientMessageId: "public-message",
          text: "public route content",
        }),
      },
    );
    expect(sent.status).toBe(201);
    const submission = await sent.json<{ sequence: number }>();
    expect(await live.next()).toMatchObject({
      type: "event",
      event: { sequence: submission.sequence, content: "public route content" },
    });
    const events = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/events?deviceId=${deviceId}&after=0&limit=10`,
    );
    expect(await events.json()).toMatchObject({
      events: [{ sequence: submission.sequence, content: "public route content" }],
    });
    const acked = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/ack`,
      {
        method: "POST",
        body: JSON.stringify({ throughCursor: submission.sequence }),
      },
    );
    expect(acked.status).toBe(200);
    const revoked = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}`,
      { method: "DELETE" },
    );
    expect(revoked.status).toBe(204);
    live.close();
  });

  it("replaces and revokes an active device push token without echoing it", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Push isolation",
    });
    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "push-isolation-event",
      text: "generic wake only",
    });
    const before = await runInDurableObject(gateway.stub, (_instance, state) => ({
      device: state.storage.sql
        .exec<{ expires_at: number; last_ack_cursor: number }>(
          `SELECT expires_at, last_ack_cursor FROM devices
           WHERE device_id = ?`,
          deviceId,
        )
        .one(),
      recipients: state.storage.sql
        .exec<{ count: number }>("SELECT COUNT(*) AS count FROM event_recipients")
        .one().count,
      dispatches: state.storage.sql
        .exec<{ count: number }>("SELECT COUNT(*) AS count FROM push_dispatches")
        .one().count,
    }));
    const path =
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/push-token`;
    const firstToken = "c123456789012345678901";
    const registered = await appFetch(accountId, path, {
      method: "PUT",
      body: JSON.stringify({ provider: "fcm", token: firstToken }),
    });
    expect(registered.status).toBe(204);
    expect(await registered.text()).toBe("");

    const replacement = "a".repeat(64);
    const replaced = await appFetch(accountId, path, {
      method: "PUT",
      body: JSON.stringify({ provider: "apns", token: replacement }),
    });
    expect(replaced.status).toBe(204);
    expect(await replaced.text()).toBe("");
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const row = state.storage.sql
        .exec<{
          provider: string;
          token_revision: number;
          token_nonce: ArrayBuffer;
          token_ciphertext: ArrayBuffer;
        }>("SELECT * FROM device_push_registrations WHERE device_id = ?", deviceId)
        .one();
      expect(row.provider).toBe("apns");
      expect(Reflect.get(row, "registered_at")).toBeNull();
      expect(row.token_revision).toBe(2);
      expect(row.token_nonce.byteLength).toBe(12);
      expect(row.token_ciphertext.byteLength).toBeGreaterThan(16);
      for (const token of [firstToken, replacement]) {
        const needle = new TextEncoder().encode(token);
        expect(containsBytes(new Uint8Array(row.token_nonce), needle)).toBe(false);
        expect(containsBytes(new Uint8Array(row.token_ciphertext), needle)).toBe(
          false,
        );
      }
      const device = state.storage.sql
        .exec<{ expires_at: number; last_ack_cursor: number }>(
          `SELECT expires_at, last_ack_cursor FROM devices
           WHERE device_id = ?`,
          deviceId,
        )
        .one();
      expect(device).toEqual(before.device);
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM event_recipients")
          .one().count,
      ).toBe(before.recipients);
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM push_dispatches")
          .one().count,
      ).toBe(before.dispatches);
      const wakePayloads = state.storage.sql
        .exec<{ payload_json: string }>("SELECT payload_json FROM push_dispatches")
        .toArray();
      for (const payload of wakePayloads) {
        expect(payload.payload_json).not.toContain(firstToken);
        expect(payload.payload_json).not.toContain(replacement);
      }
      expectNoSqlCanaries(state.storage.sql, [firstToken, replacement]);
    });

    const revoked = await appFetch(accountId, path, { method: "DELETE" });
    expect(revoked.status).toBe(204);
    expect(await revoked.text()).toBe("");
    expect((await appFetch(accountId, path, { method: "DELETE" })).status).toBe(
      204,
    );
    await expectNoPushRegistrations(gateway.stub);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ push_revision: number }>(
            "SELECT push_revision FROM devices WHERE device_id = ?",
            deviceId,
          )
          .one().push_revision,
      ).toBe(4);
    });
  });

  it.each([
    { provider: "apns", token: "a1".repeat(16), environment: "sandbox", topic: "net.unboundchat.app" },
    { provider: "apns", token: "a1".repeat(16), environment: "foreign", topic: "net.unboundchat.app" },
    { provider: "apns", token: "a1".repeat(16), environment: "sandbox" },
    { provider: "fcm", token: "synthetic-fcm-token", environment: "sandbox", topic: "net.unboundchat.app" },
  ])("refuses unconfigured or malformed APNs context before registration mutation: %j", async body => {
    const accountId = crypto.randomUUID(), gateway = await enrollGateway(accountId), deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const before = await runInDurableObject(gateway.stub, (_instance, state) => state.storage.sql.exec("SELECT * FROM devices WHERE device_id=?", deviceId).one());
    const response = await appFetch(accountId, `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/push-token`, { method: "PUT", body: JSON.stringify(body) });
    expect(response.status).toBe(422);
    await expectNoPushRegistrations(gateway.stub);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec("SELECT * FROM devices WHERE device_id=?", deviceId).one()).toEqual(before);
      expect(state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM push_deliveries").one().count).toBe(0);
    });
  });

  it("idempotently revokes only the named device push token", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceA = crypto.randomUUID();
    const deviceB = crypto.randomUUID();
    for (const deviceId of [deviceA, deviceB]) {
      await gateway.stub.registerDevice({ ...gateway.access, deviceId });
      const registered = await appFetch(
        accountId,
        `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/push-token`,
        {
          method: "PUT",
          body: JSON.stringify({ provider: "fcm", token: `token-${deviceId}` }),
        },
      );
      expect(registered.status).toBe(204);
    }

    const deviceAPath =
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceA}/push-token`;
    expect((await appFetch(accountId, deviceAPath, { method: "DELETE" })).status).toBe(
      204,
    );
    expect((await appFetch(accountId, deviceAPath, { method: "DELETE" })).status).toBe(
      204,
    );

    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ device_id: string }>(
            "SELECT device_id FROM device_push_registrations ORDER BY device_id",
          )
          .toArray(),
      ).toEqual([{ device_id: deviceB }]);
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM devices")
          .one().count,
      ).toBe(2);
    });
  });

  it("binds push registration to one active device and never restores it", async () => {
    const accountId = crypto.randomUUID();
    const strangerId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const firstDevice = crypto.randomUUID();
    const secondDevice = crypto.randomUUID();
    for (const deviceId of [firstDevice, secondDevice]) {
      await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    }
    const firstPath =
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${firstDevice}/push-token`;
    const secondPath =
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${secondDevice}/push-token`;
    expect(
      (
        await appFetch(accountId, firstPath, {
          method: "PUT",
          body: JSON.stringify({ provider: "fcm", token: "first-device-token" }),
        })
      ).status,
    ).toBe(204);
    expect(
      (
        await appFetch(accountId, secondPath, {
          method: "PUT",
          body: JSON.stringify({ provider: "fcm", token: "second-device-token" }),
        })
      ).status,
    ).toBe(204);
    expect(
      (
        await appFetch(strangerId, firstPath, {
          method: "PUT",
          body: JSON.stringify({ provider: "fcm", token: "foreign-device-token" }),
        })
      ).status,
    ).toBe(404);

    expect(
      (
        await appFetch(
          accountId,
          `/v1/relay/gateways/${gateway.gatewayId}/devices/${firstDevice}`,
          { method: "DELETE" },
        )
      ).status,
    ).toBe(204);
    expect(
      (
        await appFetch(accountId, firstPath, {
          method: "PUT",
          body: JSON.stringify({ provider: "fcm", token: "revoked-device-token" }),
        })
      ).status,
    ).toBe(404);
    expect((await appFetch(accountId, firstPath, { method: "DELETE" })).status).toBe(
      404,
    );

    await gateway.stub.registerDevice({ ...gateway.access, deviceId: firstDevice });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const rows = state.storage.sql
        .exec<{ device_id: string }>(
          "SELECT device_id FROM device_push_registrations ORDER BY device_id",
        )
        .toArray();
      expect(rows).toEqual([{ device_id: secondDevice }]);
      const revisions = state.storage.sql
        .exec<{ device_id: string; push_revision: number }>(
          `SELECT device_id, push_revision FROM devices
           WHERE device_id IN (?, ?) ORDER BY device_id`,
          firstDevice,
          secondDevice,
        )
        .toArray();
      const byDevice = new Map(
        revisions.map((row) => [row.device_id, row.push_revision]),
      );
      expect(byDevice.get(firstDevice)).toBe(3);
      expect(byDevice.get(secondDevice)).toBe(1);
      state.storage.sql.exec(
        "UPDATE devices SET expires_at = 0 WHERE device_id = ?",
        firstDevice,
      );
    });
    expect(
      (
        await appFetch(accountId, firstPath, {
          method: "PUT",
          body: JSON.stringify({ provider: "fcm", token: "expired-device-token" }),
        })
      ).status,
    ).toBe(404);
    expect((await appFetch(accountId, firstPath, { method: "DELETE" })).status).toBe(
      404,
    );
    expect((await appFetch(accountId, secondPath, { method: "DELETE" })).status).toBe(
      204,
    );
  });

  it("enforces push-token method, exact body, and provider shape", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const path =
      `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/push-token`;
    const wrongMethod = await appFetch(accountId, path, { method: "POST" });
    expect(wrongMethod.status).toBe(405);
    expect(wrongMethod.headers.get("allow")).toBe("PUT, DELETE");
    for (const body of [
      { provider: "fcm", token: "valid-private-token", extra: true },
      { provider: "other", token: "valid-private-token" },
      { provider: "fcm", token: "has whitespace token" },
      { provider: "apns", token: "a".repeat(63) },
      { provider: "apns", token: "g".repeat(64) },
    ]) {
      const response = await appFetch(accountId, path, {
        method: "PUT",
        body: JSON.stringify(body),
      });
      expect(response.status).toBe(422);
      expect(await response.text()).not.toContain(String(body.token));
    }
    expect(
      (
        await appFetch(accountId, path, {
          method: "PUT",
          body: JSON.stringify({
            provider: "apns",
            token: "ab".repeat(33),
          }),
        })
      ).status,
    ).toBe(204);
    expect(
      (
        await appFetch(accountId, path, {
          method: "DELETE",
          body: JSON.stringify({ token: "must-not-be-accepted" }),
        })
      ).status,
    ).toBe(422);
  });

  it("enforces JSON media type, body limits, and method responses", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const missingType = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/channels`,
      {
        method: "POST",
        headers: { authorization: bearerFor(accountId) },
        body: JSON.stringify({ displayName: "No type" }),
      },
    );
    expect(missingType.status).toBe(415);
    const tooLarge = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/channels`,
      {
        method: "POST",
        headers: { "content-length": String(64 * 1024 + 1) },
        body: "{}",
      },
    );
    expect(tooLarge.status).toBe(413);
    const wrongMethod = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}/channels`,
      { method: "PUT" },
    );
    expect(wrongMethod.status).toBe(405);
    expect(wrongMethod.headers.get("allow")).toBe("GET, POST");
    for (const response of [missingType, tooLarge, wrongMethod]) {
      expect(response.headers.get("cache-control")).toBe("no-store");
    }
  });

  // Each independent lifecycle keeps the normal per-test deadline.
  it("purges a gateway and its push state on repeated deletion", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    const gatewayDevice = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: gatewayDevice });
    await gateway.stub.registerPushToken({
      ...gateway.access,
      deviceId: gatewayDevice,
      provider: "fcm",
      token: "gateway-purge-private-token",
    });
    const removed = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}`,
      { method: "DELETE" },
    );
    expect(removed.status).toBe(204);
    const removedAgain = await appFetch(
      accountId,
      `/v1/relay/gateways/${gateway.gatewayId}`,
      { method: "DELETE" },
    );
    expect(removedAgain.status).toBe(204);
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
    await expectNoPushRegistrations(gateway.stub);
    await expectNoProviderAdmission(gateway.stub);
  });

  it("purges a service-authorized account and its push state on repeated deletion", async () => {
    const serviceAccount = crypto.randomUUID();
    const serviceGateway = await enrollGateway(serviceAccount);
    const serviceDevice = crypto.randomUUID();
    await serviceGateway.stub.registerDevice({
      ...serviceGateway.access,
      deviceId: serviceDevice,
    });
    await serviceGateway.stub.registerPushToken({
      ...serviceGateway.access,
      deviceId: serviceDevice,
      provider: "fcm",
      token: "service-purge-private-token",
    });
    const denied = await SELF.fetch(
      `https://relay.test/internal/v1/accounts/${serviceAccount}/purge`,
      { method: "POST", headers: { authorization: bearerFor(serviceAccount) } },
    );
    expect(denied.status).toBe(401);
    const purged = await SELF.fetch(
      `https://relay.test/internal/v1/accounts/${serviceAccount}/purge`,
      {
        method: "POST",
        headers: {
          authorization: "Bearer fake-test-relay-deletion-token",
          "if-match": `"${serviceGateway.access.accountGeneration}"`,
        },
      },
    );
    expect(purged.status).toBe(204);
    expect(
      await env.GATEWAY_DIRECTORY.getByName(serviceGateway.gatewayId).lookup(
        serviceGateway.gatewayId,
      ),
    ).toBeNull();
    await expectNoPushRegistrations(serviceGateway.stub);
    await expectNoProviderAdmission(serviceGateway.stub);
    const repeated = await SELF.fetch(
      `https://relay.test/internal/v1/accounts/${serviceAccount}/purge`,
      {
        method: "POST",
        headers: {
          authorization: "Bearer fake-test-relay-deletion-token",
          "if-match": `"${serviceGateway.access.accountGeneration}"`,
        },
      },
    );
    expect(repeated.status).toBe(204);
  });

  it("purges an app account and its push state on repeated deletion", async () => {
    const userAccount = crypto.randomUUID();
    const userGateway = await enrollGateway(userAccount);
    const userDevice = crypto.randomUUID();
    await userGateway.stub.registerDevice({
      ...userGateway.access,
      deviceId: userDevice,
    });
    await userGateway.stub.registerPushToken({
      ...userGateway.access,
      deviceId: userDevice,
      provider: "fcm",
      token: "account-purge-private-token",
    });
    const accountDeleted = await appFetch(userAccount, "/v1/relay/account", {
      method: "DELETE",
      headers: {
        "if-match": `"${userGateway.access.accountGeneration}"`,
      },
    });
    expect(accountDeleted.status).toBe(204);
    const accountDeletedAgain = await appFetch(
      userAccount,
      "/v1/relay/account",
      {
        method: "DELETE",
        headers: {
          "if-match": `"${userGateway.access.accountGeneration}"`,
        },
      },
    );
    expect(accountDeletedAgain.status).toBe(204);
    expect(
      await env.GATEWAY_DIRECTORY.getByName(userGateway.gatewayId).lookup(
        userGateway.gatewayId,
      ),
    ).toBeNull();
    await expectNoPushRegistrations(userGateway.stub);
    await expectNoProviderAdmission(userGateway.stub);
    await runInDurableObject(
      env.RELAY_ACCOUNT.getByName(userAccount),
      async (_instance, state) => {
        expect(
          state.storage.sql
            .exec<{ generation: string }>(
              `SELECT generation FROM account_tombstones
               WHERE singleton = 1`,
            )
            .one().generation,
        ).toBe(userGateway.access.accountGeneration);
        for (const table of ["account_meta", "reservations", "rate_windows"]) {
          expect(
            state.storage.sql
              .exec<{ count: number }>(
                `SELECT COUNT(*) AS count FROM ${table}`,
              )
              .one().count,
          ).toBe(0);
        }
      },
    );
  });
});

function containsBytes(haystack: Uint8Array, needle: Uint8Array): boolean {
  if (needle.byteLength === 0 || needle.byteLength > haystack.byteLength) {
    return false;
  }
  for (let offset = 0; offset <= haystack.byteLength - needle.byteLength; offset += 1) {
    let matches = true;
    for (let index = 0; index < needle.byteLength; index += 1) {
      if (haystack[offset + index] !== needle[index]) {
        matches = false;
        break;
      }
    }
    if (matches) return true;
  }
  return false;
}

function expectNoSqlCanaries(sql: SqlStorage, canaries: string[]): void {
  const needles = canaries.map((canary) => new TextEncoder().encode(canary));
  const tables = sql
    .exec<{ name: string }>(
      `SELECT name FROM sqlite_master WHERE type = 'table'
       AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '_cf_%'`,
    )
    .toArray();
  for (const { name } of tables) {
    const quoted = `"${name.replaceAll('"', '""')}"`;
    for (const row of sql.exec(`SELECT * FROM ${quoted}`).raw()) {
      for (const value of row) {
        const bytes = value instanceof ArrayBuffer
          ? new Uint8Array(value)
          : new TextEncoder().encode(String(value ?? ""));
        for (const needle of needles) {
          expect(containsBytes(bytes, needle), `${name} contains a token canary`)
            .toBe(false);
        }
      }
    }
  }
}

async function expectNoPushRegistrations(
  gateway: DurableObjectStub<import("../src/gateway-relay").GatewayRelay>,
): Promise<void> {
  await runInDurableObject(gateway, (_instance, state) => {
    expect(
      state.storage.sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM device_push_registrations",
        )
        .one().count,
    ).toBe(0);
  });
}

async function expectNoProviderAdmission(
  gateway: DurableObjectStub<import("../src/gateway-relay").GatewayRelay>,
): Promise<void> {
  await runInDurableObject(gateway, (_instance, state) => {
    expect(
      state.storage.sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM push_provider_admission",
        )
        .one().count,
    ).toBe(0);
  });
}
