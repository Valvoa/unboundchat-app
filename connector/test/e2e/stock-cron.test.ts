// SPDX-License-Identifier: MIT
import { homeTargetConfiguration } from "../../src/core/hermes-home-target";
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

for (const native of [false, true]) for (const route of ["root", "thread"]) {
  stockHermesTest(`stock cron ${native ? "v0.22.5" : "v0.22.2"} (${route}): origin delivers once; explicit relay reports failure`, async ({ python, upstream }) => {
    // Keep stock's private control socket within sun_path, inside this worktree.
    const dir = mkdtempSync(join(resolve(import.meta.dir, ".."), ".c-"));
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
        ownerId: store.binding(binding).owner_id, clock: { id: "cron-test", now: () => clock },
      });
    } });
    const config = { dataDir: join(dir, "connector"), hermes: { home: join(dir, "h") }, listen: { host: "127.0.0.1", port: 0 } };
    const created = await core.createBinding(config, "default");
    const running = await core.startConnector(config);
    const enrolled = await (await fetch(running.listenUrl + "/relay/enroll", { method: "POST", body: JSON.stringify({ gatewayId: created.binding.id, enrollmentToken: created.enrollmentToken }) })).json() as any;
    phone.scope = transport.enrollScope(phone.device.id);
    await phone.connect();
    async function request(operation: "events" | "conversations" | "actions", action?: unknown): Promise<any> {
      clock += 16000;
      const body = operation === "actions" ? action : { query: {
        protocolVersion: 3, accept: capabilities.join(","), ...phone.scope, after: 0, limit: 100,
      } };
      const sent = await phone.send(operation, body);
      await transport.poll(phone.device.id); await transport.flush(); await phone.fetch();
      const reply = phone.messages.find(m => m.request_id === sent.request_id);
      expect(reply?.operation).toBe(`${operation}_result`);
      return reply.body;
    }
    const root = (await request("conversations")).conversations[0];
    const conversationId = route === "root" ? root.conversationId : crypto.randomUUID();
    const child = Bun.spawn([python, resolve(import.meta.dir, "stock-cron.fixture.py")], {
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
        if (part.done) throw Error("stock_cron_fixture_closed");
        pending += new TextDecoder().decode(part.value);
      }
      const end = pending.indexOf("\n"), value = JSON.parse(pending.slice(0, end));
      pending = pending.slice(end + 1);
      expect(value.failed, JSON.stringify(value)).toBeUndefined();
      return value;
    }
    const events = async () => (await request("events")).events as any[];
    async function until(predicate: (event: any) => boolean) {
      const deadline = Date.now() + 35000;
      while (Date.now() < deadline) {
        const found = (await events()).filter(e => e.direction === "hermes_to_app" && predicate(e));
        if (found.length) return found;
        await Bun.sleep(20);
      }
      child.stdin.write('{"inspect":true}\n');
      throw Error("stock_cron_delivery_timeout: " + JSON.stringify(await line()));
    }
    const timeout = setTimeout(() => child.kill(), 150000);
    try {
      child.stdin.write(JSON.stringify({ homeTargetConfiguration, native, channel: root.channelId, conversation: conversationId,
        env: { GATEWAY_RELAY_ID: enrolled.gatewayId, GATEWAY_RELAY_SECRET: enrolled.secret, GATEWAY_RELAY_URL: running.listenUrl } }) + "\n");
      expect(await line()).toEqual({ ready: true });
      for (const mode of ["omitted", "origin", "explicit"]) {
        await request("actions", { type: "send_text", channelId: root.channelId, conversationId,
          clientMessageId: crypto.randomUUID(), text: `stock-cron-create-${mode}` });
        await until(e => e.content === `stock-cron-saved-${mode}`);
        // Creation/admission alone cannot count as a scheduled delivery.
        expect((await events()).filter(e => e.content === `stock-cron-delivered-${mode}`)).toHaveLength(0);
        child.stdin.write(JSON.stringify({ mode }) + "\n");
        const result = await line();
        expect(result.origin).toMatchObject({ platform: "relay", chat_id: root.channelId });
        expect(result.origin.thread_id ?? null).toBe(route === "root" ? null : conversationId);
        expect(result.sources).toHaveLength(["omitted", "origin", "explicit"].indexOf(mode) + 1);
        for (const source of result.sources) expect(source).toEqual({ platform: "relay", chat_id: root.channelId,
          thread_id: route === "root" ? null : conversationId });
        if (mode === "explicit") {
          expect(result.deliver).toBe(`relay:${root.channelId}:${conversationId}`);
          expect(result.last_status).toBe("blocked_config");
          expect(result.last_error).toContain("delivery platform 'relay' is not a known cron delivery target");
          expect(result.scheduled_calls).toBe(0);
        } else {
          expect(result.count).toBe(1);
          expect(result.deliver).toBe("origin");
          expect(result.last_status, JSON.stringify(result)).toBe("ok");
          expect(result.last_delivery_error ?? null).toBeNull();
          expect(result.scheduled_calls).toBe(1);
        }
        const delivered = await until(e => mode === "explicit"
          ? e.content.includes("delivery platform 'relay' is not a known cron delivery target")
          : e.content.includes(`stock-cron-delivered-${mode}`));
        expect(delivered).toHaveLength(1);
        expect(delivered[0]).toMatchObject({ channelId: root.channelId, conversationId, direction: "hermes_to_app",
          type: "message_created", metadata: { contentKind: "text" } });
        // A second real tick plus mailbox polling cannot duplicate the send or
        // replace stock's refusal with a successful scheduler receipt.
        child.stdin.write('{}\n');
        const idle = await line();
        expect(idle.idle_count).toBe(0);
        expect(idle.scheduled_calls[mode] ?? 0).toBe(mode === "explicit" ? 0 : 1);
        const again = (await events()).filter(e => e.direction === "hermes_to_app" && (mode === "explicit"
          ? e.content.includes("delivery platform 'relay' is not a known cron delivery target")
          : e.content.includes(`stock-cron-delivered-${mode}`)));
        expect(again).toHaveLength(1);
      }
      expect((await events()).filter(e => e.content.includes("stock-cron-delivered-explicit"))).toHaveLength(0);
      expect((await events()).some(e => e.content.includes('📬 No home channel is set for Relay.'))).toBe(false);
      // Bare commands still reach stock; removing a suggestion must not intercept them.
      await request("actions", { type: "send_text", channelId: root.channelId, conversationId,
        clientMessageId: crypto.randomUUID(), text: "/sethome" });
      const refusal = await until(e => e.content.includes("Relay does not authenticate this logical home target"));
      expect(refusal[0]).toMatchObject({ channelId: root.channelId, conversationId });
    } finally {
      clearTimeout(timeout);
      child.stdin.end();
      await Promise.race([child.exited, Bun.sleep(5000)]);
      if (child.exitCode === null) child.kill();
      await child.exited;
      await stderr;
      phone.close(); await running.stop(); await host.close(); encrypted.destroy();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 160000, native);
}
