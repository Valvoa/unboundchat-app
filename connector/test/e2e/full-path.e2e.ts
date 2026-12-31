// SPDX-License-Identifier: MIT
import { assertReleased, rebind } from "../support/ports";
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { createConnectorCore } from "../../src/core";
import { ControlPairingProvider } from "../../src/e2e/cli-provider";
import { AppDevice } from "../support/app-device";
import { mailboxDeliveryLoss } from "../support/mailbox-delivery";
import * as c from "../support/crypto";
import * as p from "../support/protocol";

const python = process.env.UNBOUND_E2E_HERMES_PYTHON, source = process.env.UNBOUND_E2E_HERMES_SRC;

test.skipIf(!python || !source)("full path: stock Hermes, SAS, encrypted app, prompt CAS, files, queued restart and mailbox canaries", async () => {
  const gitDir = resolve(source!, ".git"), head = readFileSync(join(gitDir, "HEAD"), "utf8").trim();
  expect(head.startsWith("ref: ") ? readFileSync(join(gitDir, head.slice(5)), "utf8").trim() : head).toBe("91483c6294d6e4cfc28ea18bf97badff33eb82e0");
  const scratch = resolve(import.meta.dir, "../../build/e2e"); mkdirSync(scratch, { recursive: true, mode: 0o700 });
  const root = mkdtempSync(join(scratch, "full-path-"));
  for (const name of ["home", "tmp", "hermes", "config", "cache"]) mkdirSync(join(root, name), { mode: 0o700 });
  const tlsKey = join(root, "tls.key"), tlsCert = join(root, "tls.crt");
  const tls = Bun.spawnSync(["openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", "/dev/null", "-keyout", tlsKey, "-out", tlsCert, "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"], { stdout: "ignore", stderr: "ignore" });
  expect(tls.exitCode).toBe(0);
  const cert = readFileSync(tlsCert, "utf8"), witnessKey = c.random(32), witnessPublic = c.hex(await c.publicKey("Ed25519", witnessKey));
  let app!: AppDevice, through = 0, ledgerHash = "00".repeat(32), mirrored = 0;
  const checkpoints = new Map<number, any>();
  const witness = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(request) {
    const signed = await request.json() as any, body = signed.body;
    if (!app?.list || !await c.verify(c.unhex(app.list.body.connector.sign_key), c.cat(p.domain("ledger-witness-request"), c.C(body)), c.unhex(signed.signature))) return new Response(null, { status: 403 });
    if (body.operation === "latest") return Response.json(checkpoints.get(through));
    if (checkpoints.has(body.record.seq)) return Response.json(checkpoints.get(body.record.seq));
    expect(body.previousHash).toBe(ledgerHash); expect(body.record.seq).toBe(through + 1);
    expect(body.hash).toBe(c.hex(await c.sha(c.cat(c.unhex(ledgerHash), c.C(body.record)))));
    through++; ledgerHash = body.hash; mirrored++;
    const checkpointBody = { v: 1, binding: body.binding, ledgerThrough: through, ledgerHash, list_hash: c.hex(await c.sha(c.C(app.list))), epoch: app.list.body.epoch };
    const checkpoint = { body: checkpointBody, signature: c.hex(await c.sign(witnessKey, c.cat(p.domain("ledger-checkpoint"), c.C(checkpointBody)))) };
    checkpoints.set(through, checkpoint); return Response.json(checkpoint);
  } });
  const core = createConnectorCore();
  let config = { dataDir: join(root, "connector"), listen: { host: "127.0.0.1", port: 0 }, e2e: { port: 0, tlsKey, tlsCert, witness: { url: `http://127.0.0.1:${witness.port}/witness`, publicKey: witnessPublic } } };
  const created = await core.createBinding(config, "default");
  let running = await core.startConnector(config);
  const loss = mailboxDeliveryLoss();
  let child: ReturnType<typeof Bun.spawn<"pipe", "pipe", "pipe">> | undefined;
  let diagnostics: Promise<string> | undefined;
  try {
    expect(running.status().bindings[0]!.pairing?.state).toBe("unpaired");
    expect((await fetch(running.listenUrl + `/v1/relay/gateways/${created.binding.id}/devices`, { method: "POST", body: "{}" })).status).toBe(404);
    const provider = new ControlPairingProvider(), qr = await provider.payload(config.dataDir);
    app = await new AppDevice(qr.url as string, cert, created.binding.id).init();
    const finish = provider.finish(config.dataDir, async question => { const sas = question.match(/[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}/)?.[0]; expect(sas).toBe(appSas); return true; });
    let appSas = "";
    await app.pair(qr, async sas => { appSas = sas; });
    await finish;
    await app.connect();
    await app.wait(m => m.operation === "device_scope");
    expect(app.messages[0].operation).toBe("membership_result");
    expect(running.status().bindings[0]!.pairing?.devices).toEqual([`SHA256:${c.hex(await c.sha(c.unhex(app.device.sign_key)))}`]);
    child = Bun.spawn([python!, resolve(import.meta.dir, "full-path.fixture.py")], { cwd: root, stdin: "pipe", stdout: "pipe", stderr: "pipe", env: { PATH: "/usr/bin:/bin", HOME: join(root, "home"), TMPDIR: join(root, "tmp"), XDG_CONFIG_HOME: join(root, "config"), XDG_CACHE_HOME: join(root, "cache"), HERMES_HOME: join(root, "hermes"), PYTHONPATH: resolve(source!), PYTHONDONTWRITEBYTECODE: "1", PYTHONUNBUFFERED: "1", NO_PROXY: "*" } });
    diagnostics = new Response(child.stderr).text();
    const frames = child.stdout.getReader(); let pending = "";
    const next = async () => { while (!pending.includes("\n")) { const row = await frames.read(); if (row.done) throw Error("stock_fixture_ended"); pending += new TextDecoder().decode(row.value); } const index = pending.indexOf("\n"), frame = JSON.parse(pending.slice(0, index)); pending = pending.slice(index + 1); return frame; };
    child.stdin.write(JSON.stringify({ base: running.listenUrl, binding: created.binding.id, token: created.enrollmentToken }) + "\n");
    expect(await next()).toEqual({ state: "ready" });
    const rootConversation = (await app.wait(m => m.operation === "conversations_result")).body.conversations[0];
    const channelId = rootConversation.channelId, conversationId = crypto.randomUUID();
    const action = { type: "send_text", channelId, conversationId, clientMessageId: crypto.randomUUID(), text: "full-path-private-message-canary" };
    expect((await app.request("actions", action)).operation).toBe("actions_result");
    const reply = await app.wait(m => m.operation === "event" && m.body.content === "echo:full-path-private-message-canary");
    expect(reply.body.conversationId).toBe(conversationId);
    expect((await app.request("actions", action)).operation).toBe("actions_result");
    await app.request("actions", { ...action, clientMessageId: crypto.randomUUID(), text: "question" });
    const prompt = (await app.wait(m => m.operation === "event" && m.body.metadata.contentKind === "prompt" && m.body.metadata.prompt.state === "open")).body;
    const answer = { type: "answer_prompt", channelId, conversationId, answerId: crypto.randomUUID(), promptMessageId: prompt.messageId, promptId: prompt.metadata.prompt.promptId, optionId: "c0", promptVersion: prompt.metadata.prompt.promptVersion };
    expect(answer.promptVersion).toMatch(/^[0-9a-f]{64}$/);
    expect((await app.request("actions", { ...answer, promptVersion: "00".repeat(32) })).body.code).toBe("prompt_outdated");
    expect((await app.request("actions", answer)).body.promptVersion).toBe(answer.promptVersion);
    expect((await app.request("actions", { ...answer, answerId: crypto.randomUUID() })).body.code).toBe("prompt_outdated");
    const clientMessageId = crypto.randomUUID(), bytes = c.utf8("full-path-private-file-canary");
    const uploaded = await app.upload(bytes, { accountGeneration: app.scope.deviceGeneration, gatewayGeneration: app.scope.deviceGeneration, deviceId: app.scope.deviceId, deviceGeneration: app.scope.deviceGeneration, channelId, conversationId, clientMessageId, direction: "app_to_hermes", mediaKind: "document", filename: "private.txt", mime: "text/plain" });
    expect((await app.request("actions", { type: "send_media", channelId, conversationId, clientMessageId, ...uploaded, mediaKind: "document", caption: "file" })).operation).toBe("actions_result");
    const media = (await app.wait(m => m.operation === "event" && m.body.content === "file-echo")).body;
    const download = await app.wait(m => m.operation === "media_manifest" && m.body.eventId === media.eventId);
    expect(download.operation).toBe("media_manifest"); expect(download.body.manifest.file_id).toBe(media.metadata.media.mediaId);
    const chunks: Uint8Array[] = [];
    for (let index = 0; index < download.body.manifest.chunks; index++) chunks.push(await p.mediaOpen(download.body.manifest, index, await app.blob("GET", download.body.manifest, index)));
    expect(c.cat(...chunks)).toEqual(bytes);
    expect(c.hex(await c.sha(c.cat(...chunks)))).toBe(download.body.manifest.sha256);
    child.stdin.write('{"op":"idle"}\n'); expect(await next()).toEqual({ state: "idle" });
    const queued = { ...action, clientMessageId: crypto.randomUUID(), text: "full-path-private-queued-canary" };
    expect((await app.request("actions", queued)).operation).toBe("actions_result");
    expect(running.status().bindings[0]!.queuedToHermes).toBe(1);
    config = { ...config, listen: { host: "127.0.0.1", port: Number(new URL(running.listenUrl).port) }, e2e: { ...config.e2e, port: Number(new URL(app.url).port) } };
    const endpoints = [running.listenUrl, app.url, ...running.status().bindings.flatMap(b => b.mcpUrl ? [b.mcpUrl] : [])];
    app.close(); await running.stop();
    assertReleased(endpoints);
    running = await rebind(() => core.startConnector(config)); await app.connect();
    await app.wait(m => m.operation === "event" && m.body.content === "echo:full-path-private-queued-canary");
    expect((await app.request("actions", queued)).operation).toBe("actions_result");
    expect(mirrored).toBeGreaterThanOrEqual(15);
    // Mailbox admission requires consecutive publications. Lose one live
    // delivery instead, so only the endpoint observes the authenticated gap.
    // Recovery never fills that prefix or authorizes repeating an action.
    const beforeRecovery = app.list;
    const beforeGap = app.sequence;
    loss.withhold({ binding: created.binding.id, recipient: app.list.body.connector.id, sender: app.device.id, seq: beforeGap + 1 });
    const missing = await app.send("protocol", { maxVersion: 3, accept: [] });
    const afterGap = await app.send("protocol", { maxVersion: 3, accept: [] });
    expect(loss.dropped).toBe(1);
    let recovery: any;
    for (let attempt = 0; attempt < 100; attempt++) {
      app.socket.send({ type: "recovery_fetch", epoch: 1, plan_id: null });
      const batch = await app.socket.next();
      if (batch.exchanges?.length >= 2) { recovery = batch.exchanges; break; }
      await Bun.sleep(25);
    }
    expect(recovery).toHaveLength(2);
    const progress = new Database(join(config.dataDir, "delivery.sqlite"), { readonly: true });
    try {
      expect(progress.query<{ through: number }, [string, string]>("SELECT through FROM e2e_streams WHERE binding=? AND epoch=1 AND sender=?").get(created.binding.id, app.device.id)?.through).toBe(beforeGap);
    } finally { progress.close(); }
    await app.fetch();
    expect(app.messages.some(m => m.request_id === missing.request_id || m.request_id === afterGap.request_id)).toBe(false);
    const plan = recovery.find((f: any) => f.body.kind === "plan"), connectorProposal = recovery.find((f: any) => f.body.kind === "proposal").body.payload.body;
    const nextSeed = c.random(32), proposalBody = { plan_id: plan.body.plan_id, binding: created.binding.id, next_epoch: 2, previous: plan.body.list_hash, endpoint_id: app.device.id, key_id: c.hex(c.random(16)), enc_key: c.hex(await c.publicKey("X25519", nextSeed)) };
    const proposal = { body: proposalBody, signature: c.hex(await c.sign(app.signing, c.cat(p.domain("key-proposal"), c.C(proposalBody)))) };
    const recoveryFrame = async (kind: string, payload: unknown, owner = false) => {
      const body = { v: 1, binding: created.binding.id, epoch: 1, list_hash: plan.body.list_hash, sender: owner ? "owner" : app.device.id, id: c.hex(c.random(16)), plan_id: plan.body.plan_id, kind, payload };
      return { body, signature: c.hex(await c.sign(owner ? app.owner : app.signing, c.cat(p.domain("recovery-exchange"), c.C(body)))) };
    };
    const nextDevice = { ...app.device, key_id: proposalBody.key_id, enc_key: proposalBody.enc_key };
    const nextList = await p.signList({ ...app.list.body, epoch: 2, previous: plan.body.list_hash, connector: { ...app.list.body.connector, key_id: connectorProposal.key_id, enc_key: connectorProposal.enc_key }, devices: [nextDevice] }, "owner", app.owner);
    app.socket.send({ type: "recovery_exchange", exchange: await recoveryFrame("proposal", proposal) });
    app.socket.send({ type: "recovery_exchange", exchange: await recoveryFrame("commit", nextList, true) });
    let rotated = false;
    for (let attempt = 0; attempt < 120; attempt++) {
      const db = new Database(join(config.dataDir, "mailbox.sqlite"), { readonly: true });
      const row = db.query<{ epoch: number }, []>("SELECT MAX(epoch) AS epoch FROM mb_lists").get(); db.close();
      if (row?.epoch === 2) { rotated = true; break; }
      await Bun.sleep(25);
    }
    expect(rotated).toBe(true);
    await p.verifyList(nextList, beforeRecovery.body.owner_key, beforeRecovery);
    app.close(); app.list = nextList; app.device = nextDevice; app.encryption.set(nextSeed); app.sequence = 0; app.through = 0; app.messages.splice(0);
    await app.connect(); await app.wait(m => m.operation === "device_scope");
    expect(app.messages[0].operation).toBe("membership_result");
    expect((await app.request("actions", queued)).operation).toBe("actions_result");
    expect((await app.wait(m => m.operation === "events_result" && m.body.events.some((e: any) => e.eventId === reply.body.eventId))).body.events.some((e: any) => e.eventId === reply.body.eventId)).toBe(true);
    const mailboxPath = join(config.dataDir, "mailbox.sqlite"), db = new Database(mailboxPath, { readonly: true });
    const rows = db.query<{ wire: Uint8Array }, []>("SELECT wire FROM mb_envelopes").all(); db.close();
    expect(rows.length).toBeGreaterThan(10);
    for (const row of rows) expect(Buffer.from(row.wire).includes(Buffer.from("full-path-private"))).toBe(false);
    expect(readFileSync(mailboxPath).includes(Buffer.from("full-path-private"))).toBe(false);
    const endpoint = new Database(join(config.dataDir, "delivery.sqlite"), { readonly: true });
    expect(endpoint.query<{ n: number }, []>("SELECT COUNT(*) AS n FROM receipts WHERE json <> '{\"encrypted\":true}'").get()!.n).toBe(0);
    endpoint.close();
    expect((await core.readLog(config.dataDir, 1000)).join("\n")).not.toContain("full-path-private");
    child.stdin.write('{"op":"done"}\n'); expect(await next()).toEqual({ state: "PASS" }); frames.releaseLock(); child.stdin.end();
    expect(await child.exited).toBe(0); expect(await diagnostics).toBe("");
  } finally {
    app?.close(); if (child && child.exitCode === null) { child.stdin.end(); child.kill(); await child.exited; } await diagnostics;
    try { await running.stop(); } finally { loss.restore(); }
    await witness.stop(true); rmSync(root, { recursive: true, force: true });
  }
}, 120000);
