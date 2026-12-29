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

for (const route of ["root", "thread"]) for (const scenario of ["fresh", "menu-then-title", "twice"]) {
  stockHermesTest(`stock /title ${scenario} (${route}) reaches a revised descriptor and topology hint`, async ({ python, upstream }) => {
    const scratch = resolve(import.meta.dir, "../../build/e2e");
    mkdirSync(scratch, { recursive: true });
    const dir = mkdtempSync(join(scratch, "stock-title-"));
    for (const name of ["home", "tmp", "hermes", "config", "cache"]) mkdirSync(join(dir, name));
    const host = hostedMailbox(), self = createIdentity(), owner = random(32);
    let transport!: E2EAppTransport, encrypted!: E2EStore, phone!: AppDevice;
    let clock = 0;
    const titleChecks: { run: () => void; cancelled: boolean }[] = [];
    const core = createConnectorCore({
      // Product delays stay unchanged; this outcome test controls when each check runs.
      titleSync: { schedule(run) {
        const task = { run, cancelled: false }; titleChecks.push(task);
        return () => { task.cancelled = true; };
      } },
      async transport(store) {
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
        ownerId: store.binding(binding).owner_id, clock: { id: "title-test", now: () => clock },
      });
    } });
    const config = { dataDir: join(dir, "connector"), hermes: { home: join(dir, "hermes") }, listen: { host: "127.0.0.1", port: 0 } };
    const created = await core.createBinding(config, "default");
    const running = await core.startConnector(config);
    const enrolled = await (await fetch(running.listenUrl + "/relay/enroll", { method: "POST", body: JSON.stringify({ gatewayId: created.binding.id, enrollmentToken: created.enrollmentToken }) })).json() as any;
    phone.scope = transport.enrollScope(phone.device.id);
    await phone.connect();
    const hints = () => phone.messages.filter(m => m.operation === "live" && m.body.event.type === "topology_changed");
    const child = Bun.spawn([python, resolve(import.meta.dir, "stock-title.fixture.py")], {
      cwd: dir, stdin: "pipe", stdout: "pipe", stderr: "pipe", env: {
        PATH: "/usr/bin:/bin", HOME: join(dir, "home"), TMPDIR: join(dir, "tmp"), HERMES_HOME: join(dir, "hermes"),
        XDG_CONFIG_HOME: join(dir, "config"), XDG_CACHE_HOME: join(dir, "cache"),
        PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: "1", PYTHONUNBUFFERED: "1", NO_PROXY: "*",
      },
    });
    const stderr = new Response(child.stderr).text();
    const reader = child.stdout.getReader();
    let pending = "";
    async function line(): Promise<any> {
      while (!pending.includes("\n")) {
        const part = await reader.read();
        if (part.done) throw Error("stock_fixture_closed");
        pending += new TextDecoder().decode(part.value);
      }
      const end = pending.indexOf("\n"), value = pending.slice(0, end);
      pending = pending.slice(end + 1);
      if (!value.startsWith("{")) return line();
      return JSON.parse(value);
    }
    async function request(path: string, method = "GET", body?: unknown) {
      const url = new URL(path, "http://127.0.0.1");
      const query = { protocolVersion: 3, accept: capabilities.join(","), ...phone.scope,
        ...Object.fromEntries([...url.searchParams].map(([key, value]) => [key, Number(value)])) };
      const operation = path.startsWith("/actions") ? "actions" : method === "PATCH" ? "patch_conversation"
        : path.startsWith("/events") ? "events" : "conversations";
      const input = operation === "patch_conversation" ? { conversationId: url.pathname.split("/").at(-1), request: body }
        : operation === "actions" ? body : { query };
      clock += 16000;
      const sent = await phone.send(operation, input);
      await transport.poll(phone.device.id); await transport.flush(); await phone.fetch();
      const reply = phone.messages.find(m => m.request_id === sent.request_id);
      expect(reply?.operation).toBe(operation === "patch_conversation" ? "conversation_result" : `${operation}_result`);
      return reply.body;
    }
    async function runTitleChecks() {
      // Run only the current scheduled turn; a failed lookup can schedule its next delay.
      for (const task of titleChecks.splice(0)) if (!task.cancelled) task.run();
      await transport.flush(); await phone.fetch();
    }
    // This bound is not the property under test because child lifetime only limits fixture cleanup after a stalled event.
    const timeout = setTimeout(() => child.kill(), 290_000);
    try {
      child.stdin.write(JSON.stringify({ env: { GATEWAY_RELAY_ID: enrolled.gatewayId, GATEWAY_RELAY_SECRET: enrolled.secret, GATEWAY_RELAY_URL: running.listenUrl } }) + "\n");
      expect(await line()).toEqual({ ready: true });
      const root = (await request("/conversations?after=0")).conversations[0];
      const conversationId = route === "root" ? root.conversationId : crypto.randomUUID();
      const descriptor = async () => (await request("/conversations?after=0")).conversations.find((c: any) => c.conversationId === conversationId);
      async function send(text: string) {
        const before = (await request("/events?after=0&limit=100")).events.length;
        const accepted = await request("/actions", "POST", { type: "send_text", channelId: root.channelId, conversationId, clientMessageId: crypto.randomUUID(), text });
        // 202 is admission, the stock adapter subsequently sends a real reply.
        // This bound is not the property under test because the assertion requires the stock reply's content, not its latency.
        const deadline = performance.now() + 90_000;
        while (performance.now() < deadline) {
          const events = (await request("/events?after=0&limit=100")).events;
          if (events.slice(before).some((e: any) => e.direction === "hermes_to_app" && (text.startsWith("/title ") ? e.content.includes(text.slice(7)) : e.content === "PONG"))) return accepted;
          await Bun.sleep(20);
        }
        throw Error("stock_reply_timeout");
      }
      async function capture(step: string, elapsedMs?: number) {
        child.stdin.write('{}\n');
        const rows = await line();
        const codes = (await core.readLog(config.dataDir, 200)).map(s => JSON.parse(s).code).filter(s => s.startsWith("title_sync_"));
        console.log(JSON.stringify({ scenario, route, step, elapsedMs, ...rows, codes, descriptor: await descriptor() }));
        return rows;
      }
      await send("PONG");
      await capture("PONG");
      const checks: { actual: any; title: string; revision: number; hints: number }[] = [];
      for (const title of scenario === "fresh" ? ["Stock name"] : ["Stock name", "Third name"]) {
        if (scenario === "menu-then-title" && title === "Third name") {
          const current = await descriptor();
          await request(`/conversations/${conversationId}`, "PATCH", { channelId: root.channelId, clientActionId: crypto.randomUUID(), expectedRevision: current.revision, title: "QA renamed" });
          await send("/title QA renamed");
          await capture("menu rename");
        }
        const before = await descriptor(), hintCount = hints().length;
        await send(`/title ${title}`);
        // This bound is not the property under test because title/revision/hint outcomes are checked with scheduled time under test control.
        const acknowledgedAt = Date.now(), deadline = performance.now() + 90_000;
        do {
          await runTitleChecks();
          if ((await descriptor()).title === title) break;
          await Bun.sleep(50);
        } while (performance.now() < deadline);
        const snapshot = await capture(title, Date.now() - acknowledgedAt);
        expect(snapshot.sessions.find((row: any) => row.chat_id === root.channelId && row.thread_id === (route === "root" ? null : conversationId)))
          .toMatchObject({ source: "relay", title, title_source: "user" });
        checks.push({ actual: await descriptor(), title, revision: before.revision + 1, hints: hints().length - hintCount });
      }
      for (const check of checks) {
        expect(check.actual).toMatchObject({ title: check.title, revision: check.revision });
        expect(check.hints).toBeGreaterThan(0);
      }
      const before = await descriptor(), hintCount = hints().length;
      await send("PONG");
      await runTitleChecks();
      expect(await descriptor()).toMatchObject({ title: before.title, revision: before.revision });
      expect(hints().length).toBe(hintCount);
    } finally {
      clearTimeout(timeout);
      child.stdin.end();
      if (child.exitCode === null) child.kill();
      await child.exited;
      await stderr;
      phone.close(); await running.stop(); await host.close(); encrypted.destroy();
      rmSync(dir, { recursive: true, force: true });
    }
  // This bound is not the property under test because multiple stock turns and their fixture startup have no total latency requirement.
  }, 300_000);
}
