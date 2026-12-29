// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { Database } from "bun:sqlite";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { Application } from "../../src/core/application";
import { MediaService } from "../../src/core/media";
import { E2EStore } from "../../src/e2e/store";
import { HostedE2ERuntime } from "../../src/e2e/hosted-runtime";
import { E2EAppTransport } from "../../src/e2e/transport";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import { createIdentity, saveIdentity } from "../../src/e2e/pairing";
import { hex, publicKey, random } from "../../src/e2e/crypto";
import { signList } from "../../src/e2e/wire";
import { AppDevice } from "../support/app-device";
import { hostedMailbox } from "../support/hosted-mailbox";

test("hosted runtime imports two default-profile CLI sessions only through E2E and retains authorization on renewal", async () => {
  const host = hostedMailbox(), scratch = join(import.meta.dir, ".scratch");
  mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, "hosted-history-")), home = join(dir, "hermes");
  mkdirSync(home);
  const path = join(home, "state.db"), db = new Database(path);
  db.exec(readFileSync(join(import.meta.dir, "../fixtures/hermes-history.sql"), "utf8"));
  for (const id of ["cli-a", "cli-b"]) {
    db.query("INSERT INTO sessions(id,source,title,started_at,message_count) VALUES(?,?,?,?,?)").run(id, "cli", `PRIVATE-TITLE-${id}`, 100, 1);
    db.query("INSERT INTO messages(session_id,role,content,timestamp) VALUES(?,?,?,?)").run(id, "user", `PRIVATE-CONTENT-${id}`, 101);
  }
  db.close(); const before = readFileSync(path);
  const core = new DeliveryStore(join(dir, "connector")), binding = core.createBinding("default").binding.id;
  const wrapping = random(32); writeFileSync(join(dir, "connector", "e2e-wrapping.key"), wrapping, { mode: 0o600 });
  const store = new E2EStore(core.db, wrapping), self = createIdentity(), owner = random(32);
  const phone = await new AppDevice(host.url, host.cert, binding).init();
  const member = await new AppDevice(host.url, host.cert, binding).init(); member.device.admin = false;
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)),
    connector: self.device, devices: [phone.device, member.device].sort((a, b) => a.id.localeCompare(b.id)) }, "owner", owner);
  phone.list = member.list = list;
  store.install(list, list.body.owner_key); saveIdentity(store, binding, self);
  store.put(binding, "boot_pair", "current", { state: "paired", secret: null, setup: {} });
  host.box.provision({ binding, connector: self.device, expires: Date.now() + 600000 });
  const runtime = await HostedE2ERuntime.start({ dataDir: join(dir, "connector"), listen: { host: "127.0.0.1", port: 0 },
    e2e: { hosted: { url: host.url, binding, profile: "default" } } }, core, { env: { ...process.env, HERMES_HOME: home } });
  clearInterval(Reflect.get(runtime, "timer"));
  const app = new Application(core, runtime, new MediaService(core), () => {}); Reflect.set(runtime, "port", app);
  const realConnect = WssMailboxClient.connect;
  let now = 0;
  const activate = async () => {
    const connect = spyOn(WssMailboxClient, "connect").mockImplementation((url, id, identity, signal, ca, routing) => realConnect(url, id, identity, signal, host.cert, routing));
    try { await Reflect.get(runtime, "activate").call(runtime); } finally { connect.mockRestore(); }
    const active = Reflect.get(runtime, "transport") as E2EAppTransport;
    active.services.clock = { id: "hosted-history", now: () => now };
    return active;
  };
  let transport: E2EAppTransport;
  const request = async (operation: string, body: unknown, device = phone) => {
    now += 16000;
    const sent = await device.send(operation, body);
    await transport.poll(device.device.id); await transport.flush(); await phone.fetch();
    return phone.messages.find(m => m.request_id === sent.request_id)!;
  };
  try {
    transport = await activate();
    phone.scope = transport.enrollScope(phone.device.id); member.scope = transport.enrollScope(member.device.id);
    await phone.connect(); await member.connect();
    const body = { command: "list", after: "", limit: 20 };
    // A direct request opts in, but cannot strand a trusted older app.
    expect((await request("history_import_v1", body)).body.code).toBe("history_peers_upgrade_required");
    await request("protocol", { maxVersion: 3, accept: ["history_import_v1"] }, member);
    const listed = await request("history_import_v1", body);
    expect(listed.operation).toBe("history_import_v1_result");
    expect(listed.body.sessions.map((s: any) => s.session)).toEqual(["cli-a", "cli-b"]);
    expect(listed.body.sessions.every((s: any) => s.readOnly && s.importedFrom === "cli")).toBe(true);
    expect((await request("history_import_v1", body, member)).body.code).toBe("forbidden");
    const validScope = phone.scope; phone.scope = { ...validScope, deviceGeneration: "wrong" };
    expect((await request("history_import_v1", body)).operation).toBe("error"); phone.scope = validScope;
    for (const [index, session] of listed.body.sessions.entries()) {
      const job = String(index + 1).repeat(32);
      expect((await request("history_import_v1", { command: "begin", job, session: session.session })).body.state).toBe("active");
      // Hosted activation recreates the service when the mailbox session renews.
      transport = await activate();
      const page = await request("history_import_v1", { command: "page", job, cursor: { after: 0, offset: 0 } });
      expect(page.operation).toBe("history_import_v1_result");
      expect(page.body.state).toBe("complete");
      expect(page.body.events[0]).toMatchObject({ text: `PRIVATE-CONTENT-${session.session}`, role: "user", at: 101000 });
      expect(page.scope).toBeNull(); expect(page.preview).toBeNull();
    }
    const published = host.frames.filter(f => f.endpoint === self.device.id && f.input.type === "publish");
    expect(published.length).toBeGreaterThan(0);
    expect(published.every(f => f.input.envelope.header.notify_class === "silent")).toBe(true);
    for (const output of [JSON.stringify(host.frames), core.logs(1000).join(), readFileSync(core.path).toString()]) {
      expect(output).not.toContain("PRIVATE-CONTENT"); expect(output).not.toContain("PRIVATE-TITLE");
    }
    expect(core.logs(1000).join()).toContain("history_import_ok");
    expect(core.logs(1000).join()).toContain("forbidden");
    expect(readFileSync(path)).toEqual(before);
    expect(core.count("queue", binding)).toBe(0); expect(core.count("events", binding)).toBe(0);
  } finally {
    phone.close(); member.close(); await runtime.close(); await host.close(); store.destroy(); core.close(); rmSync(dir, { recursive: true, force: true });
  }
}, 30000);
