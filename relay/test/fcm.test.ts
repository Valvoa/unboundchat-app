// SPDX-License-Identifier: MIT
import { describe, expect, it, vi } from "vitest";
import { FcmClient, wakeCollapseKey } from "../src/fcm";
import { buildWakePayload } from "../src/push";
import type { ServerAlertCode } from "../src/server-alerts";
import { serviceAccountJson, testFid } from "./fcm-test-helpers";

describe("FCM HTTP v1 client", () => {
  // The mailbox wake format is identical for both connector engines.
  it.each([
    { agent: "Hermes", notify: "answer" },
    { agent: "Hermes", notify: "attention" },
    { agent: "OpenClaw", notify: "answer" },
    { agent: "OpenClaw", notify: "attention" },
  ] as const)("allows Direct Boot for a $agent E2E mailbox $notify wake with only routing metadata", async ({ agent, notify }) => {
    const requests: Request[] = [];
    const client = new FcmClient({ credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      fetcher: async (input, init) => {
        const request = new Request(input, init);
        requests.push(request);
        return request.url.includes("oauth2")
          ? Response.json({ access_token: "short-lived", expires_in: 3600 })
          : Response.json({ name: "accepted" });
      },
    });
    const payload = { v: 1 as const, binding: `gw-${agent.toLowerCase()}`, device: "ab".repeat(16), epoch: 2, cursor: 7,
      content: "sentinel private chat text", title: "private title", body: "private body", ciphertext: "private ciphertext" };

    expect(await client.sendMailbox(testFid, payload, notify)).toMatchObject({ outcome: "success" });
    expect(requests).toHaveLength(2);
    expect(await requests[1]!.json()).toEqual({
      message: {
        fid: testFid,
        data: { v: "1", binding: payload.binding, device: "ab".repeat(16), epoch: "2", cursor: "7" },
        android: {
          direct_boot_ok: true,
          priority: "HIGH",
          ttl: "86400s",
          collapse_key: await wakeCollapseKey(payload, notify === "attention" ? "needs_input" : "final"),
          restricted_package_name: "com.marko.unboundchat",
        },
      },
    });
  });

  it.each(["server_offline", "server_recovered", "server_outage_summary"] satisfies ServerAlertCode[])("leaves Direct Boot disabled for a %s server alert", async (event) => {
    let sent: unknown;
    const client = new FcmClient({ credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      fetcher: async (input, init) => {
        if (String(input).includes("oauth2")) return Response.json({ access_token: "short-lived", expires_in: 3600 });
        sent = JSON.parse(String(init?.body));
        return Response.json({ name: "accepted" });
      },
    });
    const payload = { binding: "gw-test", event, time: 1234 };

    expect(await client.sendServerAlert(testFid, payload)).toMatchObject({ outcome: "success" });
    expect(sent).toEqual({
      message: {
        fid: testFid,
        data: { binding: "gw-test", event, time: "1234" },
        android: {
          priority: "HIGH",
          ttl: "86400s",
          collapse_key: await wakeCollapseKey(payload, "needs_input"),
          restricted_package_name: "com.marko.unboundchat",
        },
      },
    });
  });

  it("sends a high priority legacy Hermes FID wake with only generic data", async () => {
    const credentials = await serviceAccountJson();
    const requests: Request[] = [];
    const fetcher = async (input: RequestInfo | URL, init?: RequestInit) => {
      const request = new Request(input, init);
      requests.push(request.clone());
      if (request.url === "https://oauth2.googleapis.com/token") {
        return Response.json({ access_token: "short-lived", expires_in: 3600 });
      }
      return Response.json({ name: "accepted" });
    };
    const client = new FcmClient({ credentialRevision: "1", serviceAccountJson: credentials, fetcher });
    const payload = buildWakePayload({
      gatewayId: "gateway-1",
      channelId: "channel-1",
      eventId: "event-1",
      sequence: 7,
    });
    Object.assign(payload, { content: "sentinel private chat text", title: "private title", body: "private body", ciphertext: "private ciphertext" });

    await expect(client.send(testFid, payload)).resolves.toMatchObject({
      outcome: "success",
    });

    expect(requests).toHaveLength(2);
    const serialized = await requests[1]!.text();
    expect(requests[1]!.url).toBe(
      "https://fcm.googleapis.com/v1/projects/test-project/messages:send",
    );
    expect(JSON.parse(serialized)).toEqual({
      message: {
        fid: testFid,
        data: {
          event_type: "unbound_relay_event",
          gateway_id: "gateway-1",
          channel_id: "channel-1",
          event_id: "event-1",
          cursor: "7",
        },
        android: {
          direct_boot_ok: true,
          priority: "HIGH",
          ttl: "2419200s",
          collapse_key: await wakeCollapseKey(payload, "final"),
          restricted_package_name: "com.marko.unboundchat",
        },
      },
    });
    expect(Object.keys(JSON.parse(serialized).message.data).sort()).toEqual([
      "channel_id", "cursor", "event_id", "event_type", "gateway_id",
    ]);
    expect(serialized).not.toContain("sentinel private chat text");
    expect(serialized).not.toContain("notification");
  });

  it("sends a wake to the explicit staging Android package", async () => {
    const credentials = await serviceAccountJson();
    const requests: Request[] = [];
    const fetcher = async (input: RequestInfo | URL, init?: RequestInit) => {
      const request = new Request(input, init);
      requests.push(request.clone());
      if (request.url === "https://oauth2.googleapis.com/token") {
        return Response.json({ access_token: "short-lived", expires_in: 3600 });
      }
      return Response.json({ name: "accepted" });
    };
    const client = new FcmClient({ credentialRevision: "1",
      serviceAccountJson: credentials,
      androidPackageName: "com.marko.unboundchat.staging",
      fetcher,
    });

    await expect(client.send(testFid, buildWakePayload({
      gatewayId: "gateway-1",
      channelId: "channel-1",
      eventId: "event-1",
      sequence: 7,
    }))).resolves.toMatchObject({ outcome: "success" });

    expect(requests).toHaveLength(2);
    expect(JSON.parse(await requests[1]!.text())).toEqual({
      message: {
        fid: testFid,
        data: {
          event_type: "unbound_relay_event",
          gateway_id: "gateway-1",
          channel_id: "channel-1",
          event_id: "event-1",
          cursor: "7",
        },
        android: {
          direct_boot_ok: true,
          priority: "HIGH",
          ttl: "2419200s",
          collapse_key: await wakeCollapseKey(buildWakePayload({ gatewayId: "gateway-1", channelId: "channel-1", eventId: "event-1", sequence: 7 }), "final"),
          restricted_package_name: "com.marko.unboundchat.staging",
        },
      },
    });
  });

  it("sends a wake to the explicit public Android package", async () => {
    const credentials = await serviceAccountJson();
    const requests: Request[] = [];
    const fetcher = async (input: RequestInfo | URL, init?: RequestInit) => {
      const request = new Request(input, init);
      requests.push(request.clone());
      if (request.url === "https://oauth2.googleapis.com/token") {
        return Response.json({ access_token: "short-lived", expires_in: 3600 });
      }
      return Response.json({ name: "accepted" });
    };
    const client = new FcmClient({ credentialRevision: "1",
      serviceAccountJson: credentials,
      androidPackageName: "com.marko.unboundchat",
      fetcher,
    });

    await expect(client.send(testFid, buildWakePayload({
      gatewayId: "gateway-1",
      channelId: "channel-1",
      eventId: "event-1",
      sequence: 7,
    }))).resolves.toMatchObject({ outcome: "success" });

    expect(requests).toHaveLength(2);
    expect(JSON.parse(await requests[1]!.text())).toEqual({
      message: {
        fid: testFid,
        data: {
          event_type: "unbound_relay_event",
          gateway_id: "gateway-1",
          channel_id: "channel-1",
          event_id: "event-1",
          cursor: "7",
        },
        android: {
          direct_boot_ok: true,
          priority: "HIGH",
          ttl: "2419200s",
          collapse_key: await wakeCollapseKey(buildWakePayload({ gatewayId: "gateway-1", channelId: "channel-1", eventId: "event-1", sequence: 7 }), "final"),
          restricted_package_name: "com.marko.unboundchat",
        },
      },
    });
  });

  it.each([
    { name: "empty", value: "" },
    { name: "whitespace", value: "   " },
    { name: "null", value: null },
    { name: "non-string", value: 7 },
    { name: "unrecognized", value: "com.marko.unboundchat.beta" },
  ])("rejects an explicitly present $name Android package before OAuth", async ({
    value,
  }) => {
    let calls = 0;
    const client = new FcmClient({ credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      androidPackageName: value,
      fetcher: async () => {
        calls++;
        return new Response(null, { status: 500 });
      },
    });

    await expect(client.send(testFid, buildWakePayload({
      gatewayId: "gateway-1",
      channelId: "channel-1",
      eventId: "event-1",
      sequence: 1,
    }))).resolves.toMatchObject({ outcome: "configuration" });
    expect(calls).toBe(0);
  });

  it("does not rebind the platform fetch receiver", async () => {
    const credentials = await serviceAccountJson();
    let client: FcmClient;
    const platformFetch = vi.fn(async function(
      this: unknown,
      input: RequestInfo | URL,
    ): Promise<Response> {
      if (this === client) throw new TypeError("Illegal invocation");
      if (String(input) === "https://oauth2.googleapis.com/token") {
        return Response.json({ access_token: "short-lived", expires_in: 3600 });
      }
      return Response.json({ name: "accepted" });
    });
    vi.stubGlobal("fetch", platformFetch);
    try {
      client = new FcmClient({ credentialRevision: "1", serviceAccountJson: credentials });

      await expect(client.send(testFid, buildWakePayload({
        gatewayId: "gateway-1",
        channelId: "channel-1",
        eventId: "event-1",
        sequence: 1,
      }))).resolves.toMatchObject({ outcome: "success" });
      expect(platformFetch).toHaveBeenCalledTimes(2);
      expect(platformFetch.mock.contexts).not.toContain(client);
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it("bounds bad credentials without making a request", async () => {
    var calls = 0;
    const client = new FcmClient({ credentialRevision: "1",
      serviceAccountJson: "x".repeat(70_000),
      fetcher: async () => {
        calls++;
        return new Response(null, { status: 500 });
      },
    });

    expect(await client.send(testFid, buildWakePayload({
      gatewayId: "gateway-1",
      channelId: "channel-1",
      eventId: "event-1",
      sequence: 1,
    }))).toMatchObject({ outcome: "configuration" });
    expect(calls).toBe(0);
  });

  it("rejects relay coordinates above the wire limit before OAuth", async () => {
    let calls = 0;
    const client = new FcmClient({ credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      fetcher: async () => {
        calls++;
        return new Response(null, { status: 500 });
      },
    });
    const payload = buildWakePayload({
      gatewayId: "x".repeat(201),
      channelId: "channel-1",
      eventId: "event-1",
      sequence: 1,
    });

    expect(await client.send(testFid, payload)).toMatchObject({
      outcome: "configuration",
    });
    expect(calls).toBe(0);
  });

  it("bounds a stalled OAuth request as transient", async () => {
    const client = new FcmClient({ credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      fetcher: async () => await new Promise<Response>(() => undefined),
      requestTimeoutMs: 5,
    });
    const started = Date.now();

    expect(await client.send(testFid, buildWakePayload({
      gatewayId: "gateway-1",
      channelId: "channel-1",
      eventId: "event-1",
      sequence: 1,
    }))).toMatchObject({ outcome: "transient" });
    expect(Date.now() - started).toBeLessThan(250);
  });

  it("bounds a stalled FCM response body as transient", async () => {
    const client = new FcmClient({ credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      fetcher: async (input) => {
        if (String(input) === "https://oauth2.googleapis.com/token") {
          return Response.json({ access_token: "short-lived", expires_in: 3600 });
        }
        return new Response(new ReadableStream({ start() {} }));
      },
      requestTimeoutMs: 5,
    });
    const started = Date.now();

    expect(await client.send(testFid, buildWakePayload({
      gatewayId: "gateway-1",
      channelId: "channel-1",
      eventId: "event-1",
      sequence: 1,
    }))).toMatchObject({ outcome: "transient" });
    expect(Date.now() - started).toBeLessThan(250);
  });

  it.each([
    { name: "delta seconds", header: "360", kind: "delta" },
    { name: "leading-zero delta", header: "000360", kind: "delta" },
    { name: "canonical date", header: "date", kind: "date" },
    { name: "past canonical date", header: "past", kind: "past" },
    { name: "huge delta", header: "9".repeat(200), kind: "maximum" },
    { name: "negative delta", header: "-1", kind: "invalid" },
    { name: "signed delta", header: "+1", kind: "invalid" },
    { name: "fractional delta", header: "1.5", kind: "invalid" },
    {
      name: "impossible calendar date",
      header: "Sun, 31 Feb 2026 12:00:00 GMT",
      kind: "invalid",
    },
    {
      name: "wrong weekday",
      header: "Sun, 08 Sep 2025 12:34:56 GMT",
      kind: "invalid",
    },
    {
      name: "non-IMF HTTP date",
      header: "Sunday, 06-Nov-94 08:49:37 GMT",
      kind: "invalid",
    },
  ])("uses strict Retry-After parsing for $name", async (testCase) => {
    const now = Date.now();
    const header = testCase.header === "date"
      ? new Date(now + 10 * 60_000).toUTCString()
      : testCase.header === "past"
      ? new Date(now - 60_000).toUTCString()
      : testCase.header;
    const client = new FcmClient({ credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      now: () => now,
      fetcher: async (input) =>
        String(input) === "https://oauth2.googleapis.com/token"
          ? Response.json({ access_token: "short-lived", expires_in: 3600 })
          : new Response("optional malformed body", {
              status: 503,
              headers: { "retry-after": header },
            }),
    });

    const result = await client.send(testFid, buildWakePayload({
      gatewayId: "gateway-1",
      channelId: "channel-1",
      eventId: "event-1",
      sequence: 1,
    }));

    const expectedDeadline = testCase.kind === "delta"
      ? now + 360_000
      : testCase.kind === "date" || testCase.kind === "past"
      ? Date.parse(header)
      : testCase.kind === "maximum"
      ? Number.MAX_SAFE_INTEGER
      : undefined;
    expect(result).toMatchObject({
      outcome: "transient",
      scope: "provider",
      floor: "standard",
      ...(expectedDeadline === undefined
        ? {}
        : { providerNotBefore: expectedDeadline }),
    });
  });

  it("deletes only an explicitly UNREGISTERED target", async () => {
    const credentials = await serviceAccountJson();
    const responses = [
      new Response(null, { status: 503 }),
      Response.json({ error: { status: "NOT_FOUND" } }, { status: 404 }),
      Response.json({
        error: {
          status: "NOT_FOUND",
          details: [{
            "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError",
            errorCode: "UNREGISTERED",
          }],
        },
      }, { status: 404 }),
    ];
    const client = new FcmClient({ credentialRevision: "1",
      serviceAccountJson: credentials,
      fetcher: async (input) => {
        const url = String(input);
        if (url === "https://oauth2.googleapis.com/token") {
          return Response.json({ access_token: "short-lived", expires_in: 3600 });
        }
        return responses.shift()!;
      },
    });
    const wake = buildWakePayload({
      gatewayId: "gateway-1",
      channelId: "channel-1",
      eventId: "event-1",
      sequence: 1,
    });

    expect(await client.send(testFid, wake)).toMatchObject({
      outcome: "transient",
      scope: "provider",
      floor: "standard",
    });
    expect(await client.send(testFid, wake)).toMatchObject({
      outcome: "configuration",
    });
    expect(await client.send(testFid, wake)).toMatchObject({
      outcome: "permanent_invalid_target",
    });
  });

  it("rejects a malformed FID permanently before OAuth", async () => {
    var calls = 0;
    const client = new FcmClient({ credentialRevision: "1",
      serviceAccountJson: "{}",
      fetcher: async () => {
        calls++;
        return new Response(null, { status: 500 });
      },
    });

    expect(await client.send("printable-but-not-a-real-fid", buildWakePayload({
      gatewayId: "gateway-1",
      channelId: "channel-1",
      eventId: "event-1",
      sequence: 1,
    }))).toMatchObject({ outcome: "permanent_invalid_target" });
    expect(calls).toBe(0);
  });
});


it("uses bounded legal collapse keys per channel and class without changing data", async () => {
  const messages: { android: { collapse_key: string }; data: Record<string, string> }[] = [];
  const client = new FcmClient({ credentialRevision: "1", serviceAccountJson: await serviceAccountJson(),
    fetcher: async (input, init) => {
      if (String(input) === "https://oauth2.googleapis.com/token") return Response.json({ access_token: "short", expires_in: 3600 });
      messages.push(JSON.parse(String(init?.body)).message);
      return Response.json({ name: "accepted" });
    },
  });
  for (const [channelId, eventClass] of [["channel/α", "final"], ["other", "final"], ["channel/α", "needs_input"]] as const) {
    expect(await client.send(testFid, buildWakePayload({ gatewayId: "gateway-1", channelId, eventId: "event-1", sequence: 1 }), eventClass)).toMatchObject({ outcome: "success" });
  }
  const keys = messages.map((m) => m.android.collapse_key);
  expect(new Set(keys).size).toBe(3);
  for (const message of messages) {
    expect(message.android.collapse_key).toMatch(/^hermes_[a-f0-9]{64}$/);
    expect(Object.keys(message.data).sort()).toEqual(["channel_id", "cursor", "event_id", "event_type", "gateway_id"]);
  }
  expect(messages[0]!.data).toEqual(messages[2]!.data);
});
