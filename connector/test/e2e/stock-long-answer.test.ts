// SPDX-License-Identifier: MIT
import { expect } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { stockHermesTest } from "../helpers/stock-hermes";
import { createConnectorCore } from "../../src/core/index";
import { E2EStore } from "../../src/e2e/store";
import { E2EAppTransport } from "../../src/e2e/transport";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import { createIdentity, saveIdentity } from "../../src/e2e/pairing";
import { hex, publicKey, random } from "../../src/e2e/crypto";
import { signList } from "../../src/e2e/wire";
import { AppDevice } from "../support/app-device";
import { hostedMailbox } from "../support/hosted-mailbox";
import { capabilities } from "../core/helpers";

/** Stock GatewayRunner + relay adapter (real ws_transport framing, real
 * `_send_with_retry` and plain-text fallback), the connector, the relay
 * mailbox code and a phone: a long non-streamed final arrives whole. */
for (const native of [false, true]) {
  stockHermesTest(`stock ${native ? "v0.22.5" : "v0.22.2"}: long ASCII and Cyrillic finals arrive whole, with one notification each`, async ({ python, upstream }) => {
    const dir = mkdtempSync(join(resolve(import.meta.dir, ".."), ".l-"));
    for (const name of ["home", "tmp", "h", "config", "cache", "runtime"]) mkdirSync(join(dir, name), { mode: 0o700 });
    const host = hostedMailbox(), self = createIdentity(), owner = random(32);
    let transport!: E2EAppTransport, encrypted!: E2EStore, phone!: AppDevice;
    let clock = 0;
    const core = createConnectorCore({ async transport(store) {
      const binding = store.bindings()[0]!.id;
      phone = await new AppDevice(host.url, host.cert, binding).init();
      encrypted = new E2EStore(store.db, random(32));
      const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)),
        connector: self.device, devices: [phone.device] }, "owner", owner);
      phone.list = list;
      encrypted.install(list, list.body.owner_key); saveIdentity(encrypted, binding, self); store.encryptReceipts(encrypted);
      host.box.provision({ binding, connector: self.device, expires: Date.now() + 600000 });
      let client = await WssMailboxClient.connect(host.url, binding, self, undefined, host.cert, "hosted");
      await client.send({ type: "register", list }); await client.receive(); await client.close();
      client = await WssMailboxClient.connect(host.url, binding, self, undefined, host.cert, "hosted");
      return transport = new E2EAppTransport(encrypted, binding, self, client, code => store.log(code), {
        ownerId: store.binding(binding).owner_id, clock: { id: "long-answer-test", now: () => clock },
      });
    } });
    const config = { dataDir: join(dir, "connector"), hermes: { home: join(dir, "h") }, listen: { host: "127.0.0.1", port: 0 } };
    const created = await core.createBinding(config, "default");
    const running = await core.startConnector(config);
    const enrolled = await (await fetch(running.listenUrl + "/relay/enroll", { method: "POST", body: JSON.stringify({ gatewayId: created.binding.id, enrollmentToken: created.enrollmentToken }) })).json() as any;
    phone.scope = transport.enrollScope(phone.device.id);
    await phone.connect();
    async function request(operation: "events" | "conversations" | "actions", action?: unknown, after = 0): Promise<any> {
      clock += 16000;
      const body = operation === "actions" ? action : { query: { protocolVersion: 3, accept: capabilities.join(","), ...phone.scope, after, limit: 100 } };
      const sent = await phone.send(operation, body);
      await transport.poll(phone.device.id); await transport.flush(); await phone.fetch();
      const reply = phone.messages.find(m => m.request_id === sent.request_id);
      expect(reply?.operation).toBe(`${operation}_result`);
      return reply.body;
    }
    async function events(): Promise<any[]> {
      const all: any[] = [];
      for (let after = 0; ;) {
        const page = await request("events", undefined, after);
        all.push(...page.events);
        if (page.events.length < 100) return all;
        after = page.events.at(-1).sequence;
      }
    }
    const root = (await request("conversations")).conversations[0];
    const child = Bun.spawn([python, resolve(import.meta.dir, "stock-long-answer.fixture.py")], {
      cwd: dir, stdin: "pipe", stdout: "pipe", stderr: "pipe", env: {
        PATH: "/usr/bin:/bin", HOME: join(dir, "home"), TMPDIR: join(dir, "tmp"), HERMES_HOME: join(dir, "h"),
        XDG_CONFIG_HOME: join(dir, "config"), XDG_CACHE_HOME: join(dir, "cache"),
        XDG_RUNTIME_DIR: join(dir, "runtime"), HERMES_TELEMETRY_ENABLED: "false",
        PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: "1", PYTHONUNBUFFERED: "1", NO_PROXY: "*",
      },
    });
    const stderr = new Response(child.stderr).text();
    const reader = child.stdout.getReader();
    let pending = "";
    async function line(): Promise<any> {
      while (!pending.includes("\n")) {
        const part = await reader.read();
        if (part.done) throw Error("stock_long_answer_fixture_closed");
        pending += new TextDecoder().decode(part.value);
      }
      const end = pending.indexOf("\n"), value = JSON.parse(pending.slice(0, end));
      pending = pending.slice(end + 1);
      expect(value.failed, JSON.stringify(value)).toBeUndefined();
      return value;
    }
    const timeout = setTimeout(() => child.kill(), 150000);
    try {
      child.stdin.write(JSON.stringify({ native, env: { GATEWAY_RELAY_ID: enrolled.gatewayId, GATEWAY_RELAY_SECRET: enrolled.secret, GATEWAY_RELAY_URL: running.listenUrl } }) + "\n");
      const ready = await line();
      expect(ready.ready).toBe(true);
      for (const [marker, answer] of Object.entries(ready.answers as Record<string, string>)) {
        await request("actions", { type: "send_text", channelId: root.channelId, conversationId: root.conversationId, clientMessageId: crypto.randomUUID(), text: marker });
        const deadline = Date.now() + 45000;
        let parts: any[] = [];
        while (Date.now() < deadline) {
          const mine = (await events()).filter(e => e.direction === "hermes_to_app" && e.type === "message_created");
          const head = mine.findIndex(e => answer.startsWith(e.content.slice(0, 200)) && e.content.length > 200);
          parts = head === -1 ? [] : mine.slice(head).filter(e => e.messageId === mine[head].messageId || e.messageId.startsWith(mine[head].messageId + ":"));
          if (parts.at(-1)?.content.endsWith(answer.slice(-7))) break;
          await Bun.sleep(50);
        }
        expect(parts.length).toBeGreaterThan(2);
        expect(parts.map(e => e.messageId)).toEqual(parts.map((e, k) => k === 0 ? parts[0].messageId : `${parts[0].messageId}:${k + 1}`));
        // Every part joins back to stock's whole final; nothing was cut at 3,500.
        expect(parts.map(e => e.content).join("\n").replace(/\s|```[^\n]*/g, "")).toBe(answer.replace(/\s|```[^\n]*/g, ""));
        expect(parts.at(-1).content.endsWith(answer.slice(-7))).toBe(true);
        // One notification: the head is an answer, every later part is silent.
        const classes = parts.map(part => phone.headers[phone.messages.findIndex(m => m.operation === "event" && m.body.eventId === part.eventId)]?.notify_class);
        expect(classes).toEqual(parts.map((_, k) => k === 0 ? "answer" : "silent"));
      }
      const all = await events();
      expect(all.some(e => /Response formatting failed|Recovered reply/.test(e.content))).toBe(false);
      const log = (await core.readLog(config.dataDir, 1000)).map(l => JSON.parse(l));
      // The Hermes socket never dropped during either turn.
      expect(log.filter(l => l.code === "hermes_connected")).toHaveLength(1);
      expect(log.filter(l => l.code.startsWith("hermes_socket_closed"))).toEqual([]);
      expect(log.filter(l => l.code === "hermes_action_rejected")).toEqual([]);
      expect(log.filter(l => l.code === "hermes_long_text_split")).toHaveLength(2);
    } finally {
      clearTimeout(timeout);
      child.stdin.end();
      await Promise.race([child.exited, Bun.sleep(5000)]);
      if (child.exitCode === null) child.kill();
      await child.exited;
      expect(await stderr, "stock fixture diagnostics (codes and locations only)").toBe("");
      phone.close(); await running.stop(); await host.close(); encrypted.destroy();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 160000, native);
}
