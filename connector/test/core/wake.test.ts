// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { createHmac } from "node:crypto";
import { harness } from "./helpers";
test("idle buffering pokes a registered loopback wake URL once and drains after reconnect", async () => {
  const h = await harness("wake");
  let pokes = 0;
  let wake!: () => void;
  const woke = new Promise<void>(resolve => {
    wake = resolve;
  });
  const target = Bun.serve({
    hostname: "127.0.0.1", port: 0, fetch(request) {
      expect(request.method).toBe("GET");
      expect(request.headers.has("authorization")).toBe(false);
      pokes++;
      wake();
      return new Response(null, { status: 204 });
    }
  });
  try {
    await h.register();
    const root = await h.root(), hermes = await h.connect();
    const signed = `${h.credentials.gatewayId}:${Math.floor(Date.now() / 1000) + 300}`;
    const token = Buffer.from(`${signed}:${createHmac("sha256", h.credentials.secret).update(signed).digest("hex")}`).toString("base64url");
    const provision = await fetch(h.running.listenUrl + "/relay/provision", { method: "POST", headers: { authorization: `Bearer ${token}` }, body: JSON.stringify({ wakeUrl: `http://127.0.0.1:${target.port}/wake` }) });
    expect(provision.status).toBe(200);
    hermes.send({ type: "going_idle" });
    expect((await hermes.next()).type).toBe("going_idle_ack");
    for (let i = 0; i < 2; i++)
      expect((await h.request("/actions", "POST", {
        type: "send_text", channelId: root.channelId, conversationId: root.conversationId, clientMessageId: crypto.randomUUID(), text: `wake ${i}`
      })).status).toBe(201);
    await Promise.race([woke, new Promise((_, reject) => setTimeout(() => reject(new Error("wake_timeout")), 1500))]);
    expect(pokes).toBe(1);
    await h.restart();
    const next = await h.connect();
    const first = await next.next();
    expect(first.event.text).toBe("wake 0");
    next.send({ type: "inbound_ack", bufferId: first.bufferId });
    expect((await next.next()).event.text).toBe("wake 1");
  }
  finally {
    await h.cleanup();
    await target.stop(true);
  }
});
