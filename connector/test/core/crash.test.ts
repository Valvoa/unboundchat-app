// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { join } from "node:path";
import { harness, Hermes } from "./helpers";
function child(dir: string, crash?: "app" | "hermes") {
  // Crash tests don't publish MCP config to Hermes. A released ephemeral port
  // may belong to another test now; endpoint/port persistence is tested in mcp/.
  const db = new Database(join(dir, "delivery.sqlite"));
  try { db.exec("UPDATE phone_mcp_config SET port=0"); }
  finally { db.close(); }
  const frames: any[] = [], waiters: {
    resolve: (v: any) => void;
    reject: (e: Error) => void;
  }[] = [];
  const proc = Bun.spawn([process.execPath, join(import.meta.dir, "crash.fixture.ts")], {
    cwd: join(import.meta.dir, "../.."), env: { ...process.env, CONNECTOR_TEST_DATA: dir, ...(crash ? { CONNECTOR_TEST_CRASH: crash } : {}) }, stdout: "pipe", stderr: "pipe", ipc(message) {
      const waiter = waiters.shift();
      if (waiter) {
        if (message.kind === "child_failed") waiter.reject(Error(`test_child_failed:${message.code}`));
        else waiter.resolve(message);
      }
      else
        frames.push(message);
    }
  });
  // Native startup/SQLite work may be descheduled beside Flutter shards.
  // IPC or actual exit settles each waiter; the test's own deadline guards hangs.
  void proc.exited.then(code => {
    for (const waiter of waiters.splice(0)) waiter.reject(Error(`test_child_exited:${code}`));
  });
  const next = () => frames.length ? (() => {
    const message = frames.shift();
    return message.kind === "child_failed" ? Promise.reject(Error(`test_child_failed:${message.code}`)) : Promise.resolve(message);
  })() : new Promise<any>((resolve, reject) => {
    if (proc.exitCode !== null) reject(Error(`test_child_exited:${proc.exitCode}`));
    else waiters.push({ resolve, reject });
  });
  return {
    proc, next, async kill() {
      proc.kill("SIGKILL");
      await proc.exited;
    }, async stop() {
      if (proc.exitCode === null) proc.send("stop");
      await proc.exited;
    }
  };
}
test("child startup does not reuse a released test-only MCP port", async () => {
  const h = await harness("crash-port");
  let owned: ReturnType<typeof child> | undefined;
  let blocker: ReturnType<typeof Bun.serve> | undefined;
  try {
    await h.running.stop();
    const db = new Database(join(h.dir, "delivery.sqlite"));
    const saved = db.query<{ port: number }, []>("SELECT port FROM phone_mcp_config").get()!;
    db.close();
    blocker = Bun.serve({ hostname: "127.0.0.1", port: saved.port, fetch: () => new Response() });
    owned = child(h.dir);
    expect((await owned.next()).kind).toBe("ready");
  } finally {
    await owned?.kill();
    await blocker?.stop(true);
    await h.cleanup();
  }
});
test("kill after commit before Hermes ACK: restart reoffers one saved delivery", async () => {
  const h = await harness("crash-hermes");
  let first: ReturnType<typeof child> | undefined, second: ReturnType<typeof child> | undefined;
  try {
    await h.register();
    const root = await h.root();
    await h.running.stop();
    first = child(h.dir, "hermes");
    const ready = await first.next();
    const hermes = new Hermes(ready.url, h.credentials.gatewayId, h.credentials.secret);
    await hermes.next();
    const requestId = crypto.randomUUID(), action = {
      op: "send", chat_id: root.channelId, content: "committed reply canary", metadata: {}
    };
    hermes.send({ type: "outbound", requestId, action });
    expect((await first.next()).kind).toBe("committed");
    await first.kill();
    first = undefined;
    second = child(h.dir);
    const reopened = await second.next();
    expect(reopened.kind).toBe("ready");
    const delivery = await second.next();
    expect(delivery.kind).toBe("delivery");
    expect(delivery.delivery.event.content).toBe("committed reply canary");
    const retry = new Hermes(reopened.url, h.credentials.gatewayId, h.credentials.secret);
    await retry.next();
    expect(await retry.action(action, requestId)).toEqual({ success: true, message_id: requestId });
    const page = await (await fetch(`${reopened.url}/v1/relay/gateways/${h.credentials.gatewayId}/events?${h.query()}&after=0`, { headers: { authorization: `Bearer ${h.token}` } })).json() as any;
    expect(page.events).toHaveLength(1);
    expect(page.events[0].eventId).toBe(delivery.delivery.event.eventId);
  }
  finally {
    if (first)
      await first.kill();
    if (second)
      await second.stop();
    await h.cleanup();
  }
});
test("kill after app write before HTTP receipt: queue and receipt survive without duplicate admission", async () => {
  const h = await harness("crash-app");
  let first: ReturnType<typeof child> | undefined, second: ReturnType<typeof child> | undefined;
  try {
    await h.register();
    const root = await h.root();
    await h.running.stop();
    first = child(h.dir, "app");
    const ready = await first.next();
    const action = {
      type: "send_text", channelId: root.channelId, conversationId: crypto.randomUUID(), clientMessageId: crypto.randomUUID(), text: "app write before ack"
    };
    const path = `/v1/relay/gateways/${h.credentials.gatewayId}/actions?${h.query()}`;
    const init = { method: "POST", headers: { authorization: `Bearer ${h.token}`, "content-type": "application/json" }, body: JSON.stringify(action) };
    let acknowledged = false;
    const pending = fetch(ready.url + path, init).then(response => {
      acknowledged = true;
      return response;
    }, error => null);
    expect((await first.next()).kind).toBe("committed");
    expect(acknowledged).toBe(false);
    await first.kill();
    first = undefined;
    expect(await pending).toBeNull();
    second = child(h.dir);
    const reopened = await second.next();
    const receipt = await (await fetch(reopened.url + path, init)).json() as any;
    expect(receipt.messageId).toBe(action.clientMessageId);
    expect(await (await fetch(reopened.url + path, init)).json()).toEqual(receipt);
    const hermes = new Hermes(reopened.url, h.credentials.gatewayId, h.credentials.secret);
    await hermes.next();
    const frame = await hermes.next();
    expect(frame.bufferId).toBe(receipt.bufferId);
    expect(frame.event.source.thread_id).toBe(action.conversationId);
    hermes.send({ type: "inbound_ack", bufferId: frame.bufferId });
    await hermes.action({ op: "get_chat_info", chat_id: root.channelId });
    await second.stop();
    second = undefined;
    await h.restart();
    expect(h.running.status().bindings[0]!.queuedToHermes).toBe(0);
    expect((await (await h.request("/events?after=0")).json() as any).events).toHaveLength(1);
  }
  finally {
    if (first)
      await first.kill();
    if (second)
      await second.stop();
    await h.cleanup();
  }
});
