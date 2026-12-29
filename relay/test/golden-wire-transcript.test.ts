// SPDX-License-Identifier: MIT
import { env, SELF } from "cloudflare:test";
import { expect, it } from "vitest";
import committed from "./golden/wire-transcript.json";
import { connectHermes, hermesAuthToken, qualifyMediaGateway, SocketDriver } from "./helpers";
import { fixtureClientIp } from "./stock-fixture";

it("preserves the enrollment → device → message → outbound → ack → media → purge wire transcript", async () => {
  // Importing the committed file also makes a missing golden fail, even outside CI.
  expect(committed).toBeDefined();
  const transcript: unknown[] = [];
  const sockets: SocketDriver[] = [];
  const account = crypto.randomUUID();
  const headers = { authorization: `Bearer test-account:${account}`, "cf-connecting-ip": fixtureClientIp(account), "content-type": "application/json" };
  async function http(path: string, method = "GET", body?: unknown, extra: HeadersInit = {}) {
    transcript.push({ direction: "client → relay", method, path, ...(body === undefined ? {} : { body }) });
    const response = await SELF.fetch(`https://relay.test${path}`, {
      method, headers: { ...headers, ...extra }, ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    const text = await response.text();
    const result: Record<string, any> | null = text ? JSON.parse(text) : null;
    transcript.push({ direction: "relay → client", status: response.status, body: result });
    return result!;
  }
  function observe(socket: SocketDriver, peer: string) {
    sockets.push(socket);
    // Observe every arrival, including unsolicited/extra frames, not only next().
    socket.socket.addEventListener("message", event => {
      for (const line of String(event.data).split("\n")) if (line.trim()) {
        transcript.push({ direction: `relay → ${peer}`, frame: JSON.parse(line) });
      }
    });
    socket.socket.addEventListener("close", event => { transcript.push({ direction: `relay → ${peer}`, close: { code: event.code, reason: event.reason } }); });
  }
  function send(socket: SocketDriver, frame: unknown) {
    transcript.push({ direction: "hermes → relay", frame });
    socket.send(frame);
  }
  try {
    // Same public enrollment sequence as enrollGateway(), recorded in full.
    const issued = await http("/v1/relay/enrollment-tokens", "POST", {});
    const enrolled = await http("/relay/enroll", "POST", { enrollmentToken: issued.enrollmentToken, gatewayId: "gw-golden-transcript" });
    const access = await env.RELAY_ACCOUNT.getByName(account).getActiveGateway(account, enrolled.gatewayId);
    if (!access) throw Error("enrollment_access_missing");
    const gateway = { gatewayId: String(enrolled.gatewayId), secret: String(enrolled.secret), deliveryKey: String(enrolled.deliveryKey), tenant: String(enrolled.tenant), accountId: account, access, stub: env.GATEWAY_RELAY.getByName(enrolled.gatewayId) };
    const base = `/v1/relay/gateways/${gateway.gatewayId}`;
    const channel = await http(`${base}/channels`, "POST", { displayName: "Golden" });
    const deviceId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
    await http(`${base}/devices`, "POST", { deviceId });
    transcript.push({ direction: "client → relay", method: "GET", path: `${base}/live?deviceId=${deviceId}`, upgrade: "websocket" });
    const liveResponse = await SELF.fetch(`https://relay.test${base}/live?deviceId=${deviceId}`, { headers: { ...headers, upgrade: "websocket" } });
    transcript.push({ direction: "relay → client", status: liveResponse.status });
    expect(liveResponse.webSocket).not.toBeNull();
    liveResponse.webSocket!.accept();
    const live = new SocketDriver(liveResponse.webSocket!);
    observe(live, "app");
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    transcript.push({ direction: "hermes → relay", method: "GET", path: "/relay", upgrade: "websocket" });
    transcript.push({ direction: "relay → hermes", status: 101 });
    observe(hermes, "hermes");
    send(hermes, { type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    const message = await http(`${base}/messages`, "POST", { channelId: channel.channelId, clientMessageId: "golden-user", text: "Golden question" });
    await live.next();
    const inbound = await hermes.next() as { bufferId: string };
    send(hermes, { type: "inbound_ack", bufferId: inbound.bufferId });
    send(hermes, { type: "outbound", requestId: "golden-outbound", action: { op: "send", chat_id: channel.channelId, message_id: "golden-answer", content: "Golden answer" } });
    await hermes.next();
    const answer = await live.next() as { event: { sequence: number } };
    await http(`${base}/devices/${deviceId}/ack`, "POST", { throughCursor: answer.event.sequence });
    expect(message.sequence).toBeLessThan(answer.event.sequence);
    await qualifyMediaGateway(gateway);
    const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
    const bytes = "Golden media bytes";
    transcript.push({ direction: "hermes → relay", method: "POST", path: "/relay/media", mime: "application/pdf", filename: "golden.pdf", body: bytes });
    const upload = await SELF.fetch("https://relay.test/relay/media", { method: "POST", headers: { authorization: `Bearer ${token}`, "cf-connecting-ip": fixtureClientIp(account), "content-type": "application/pdf", "content-length": String(bytes.length), "x-media-filename": "golden.pdf" }, body: bytes });
    const media = await upload.json<{ id: string }>();
    transcript.push({ direction: "relay → hermes", status: upload.status, body: media });
    transcript.push({ direction: "hermes → relay", method: "GET", path: `/relay/media/${media.id}` });
    const download = await SELF.fetch(`https://relay.test/relay/media/${media.id}`, { headers: { authorization: `Bearer ${token}`, "cf-connecting-ip": fixtureClientIp(account) } });
    transcript.push({ direction: "relay → hermes", status: download.status, mime: download.headers.get("content-type"), disposition: download.headers.get("content-disposition"), body: new TextDecoder().decode(await download.arrayBuffer()) });
    await http(base, "DELETE");
    await Promise.all(sockets.map(socket => socket.closed()));
    // Preserve object member order as well as frame/array order by comparing text.
    await expect(JSON.stringify(normalize(transcript, account), null, 2) + "\n").toMatchFileSnapshot("./golden/wire-transcript.json");
  } finally { for (const socket of sockets) socket.close(); }
}, 20_000);

function normalize(value: unknown, account: string): unknown {
  const ids = new Map<string, string>([[account, "<accountId>"]]);
  const identityFields = new Set(["enrollmentToken", "gatewayId", "secret", "deliveryKey", "tenant", "channelId", "deviceGeneration", "eventId", "bufferId", "id", "user_id"]);
  const timeFields = new Set(["expiresAt", "createdAt", "timestamp", "ts", "serverTime"]);
  function visit(node: unknown, key = ""): unknown {
    if (typeof node === "string" && identityFields.has(key) && node !== "gw-golden-transcript") {
      if (!ids.has(node)) ids.set(node, `<${key}:${ids.size + 1}>`);
      return ids.get(node);
    }
    if (typeof node === "number" && timeFields.has(key)) return `<${key}>`;
    if (Array.isArray(node)) return node.map(item => visit(item));
    if (node !== null && typeof node === "object") return Object.fromEntries(Object.entries(node).map(([name, item]) => [name, visit(item, name)]));
    return node;
  }
  const result = visit(value);
  // References in URL paths and chat_id share the originating ID placeholder.
  function references(node: unknown): unknown {
    if (typeof node === "string") { for (const [id, placeholder] of ids) node = (node as string).replaceAll(id, placeholder); return node; }
    if (Array.isArray(node)) return node.map(references);
    if (node !== null && typeof node === "object") return Object.fromEntries(Object.entries(node).map(([name, item]) => [name, references(item)]));
    return node;
  }
  return references(result);
}
