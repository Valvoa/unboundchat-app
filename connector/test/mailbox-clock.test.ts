// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { monotonicClock } from "../src/shared/clock";
import { bootErrorReason } from "../src/e2e/boot-pairing";
import { checkMailboxChallengeTime, MailboxAuthClock } from "../src/e2e/mailbox-clock";
import { Database } from "bun:sqlite";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { LocalMailbox, transportProof, WssMailboxClient } from "../src/e2e/mailbox";
import { startLocalMailbox } from "../src/e2e/local-server";
import { createIdentity } from "../src/e2e/pairing";
import { random } from "../src/e2e/crypto";
import { signList } from "../src/e2e/wire";

test("connector signs a fresh relay challenge when its clock is 1s behind", () => {
  const identity = createIdentity(), binding = "gw-clock";
  const challenge = { v: 1 as const, origin: "https://mailbox.example", binding, endpoint: identity.device.id, nonce: "11".repeat(32), issued: 100000, expires: 160000 };
  const proof = transportProof(challenge, identity, "wss://mailbox.example/e2e/v1", binding, 99000);
  expect(proof.challenge).toEqual(challenge);
});

for (const offset of [-1000, 0, 1000]) {
  test(`real TLS connector auth and blob proofs with relay clock offset ${offset}ms`, async () => {
    const scratch = join(import.meta.dir, ".scratch");
    mkdirSync(scratch, { recursive: true, mode: 0o700 });
    const dir = mkdtempSync(join(scratch, "mailbox-clock-"));
    const keyPath = join(dir, "tls.key"), certPath = join(dir, "tls.crt");
    const wall = 1700000000999;
    let tick = 0, phase = "tls_generation";
    const wallClock = spyOn(Date, "now").mockReturnValue(wall);
    const elapsedClock = spyOn(monotonicClock, "now").mockImplementation(() => tick);
    const clients: WssMailboxClient[] = [];
    let db: Database | undefined, server: ReturnType<typeof startLocalMailbox> | undefined;
    try {
      const generated = Bun.spawnSync(["openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", "/dev/null", "-keyout", keyPath, "-out", certPath, "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"], { stdout: "ignore", stderr: "pipe" });
      expect(generated.exitCode, `openssl exit=${generated.exitCode} signal=${generated.signalCode} stderr=${generated.stderr.toString().slice(-512)}`).toBe(0);
      const tls = { key: readFileSync(keyPath, "utf8"), cert: readFileSync(certPath, "utf8") };
      phase = "mailbox_setup";
      db = new Database(":memory:");
      const connector = createIdentity(), phone = createIdentity(true), owner = createIdentity();
      const binding = "gw-clock", now = () => wall + offset;
      let peer = connector.device;
      const options = { mailbox: new LocalMailbox(db, undefined, now), port: 0, tls, route: () => ({ binding, endpoint: peer.id }) };
      server = startLocalMailbox(options);
      options.mailbox = new LocalMailbox(db, `https://127.0.0.1:${server.port}`, now);
      const url = `wss://127.0.0.1:${server.port}/e2e/v1`;
      options.mailbox.provision({ binding, connector: connector.device, expires: now() + 600000 });
      const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: owner.device.sign_key, connector: connector.device, devices: [phone.device] }, "owner", owner.signing);
      phase = "register";
      const register = await WssMailboxClient.connect(url, binding, connector, undefined, tls.cert);
      clients.push(register);
      await register.send({ type: "register", list });
      expect((await register.receive()).type, "registration receipt").toBe("list_batch");
      await register.close();
      phase = "sender_auth";
      const sender = await WssMailboxClient.connect(url, binding, connector, undefined, tls.cert);
      clients.push(sender); sender.pinEpoch(1);
      peer = phone.device;
      phase = "recipient_auth";
      const recipient = await WssMailboxClient.connect(url, binding, phone, undefined, tls.cert);
      clients.push(recipient); recipient.pinEpoch(1);
      const file = Buffer.from(random(16)).toString("hex"), chunk = random(65552);
      phase = "blob_reserve";
      await sender.send({ type: "blob_reserve", file_id: file, chunks: 1, recipients: [phone.device.id] });
      await sender.send({ type: "fetch", epoch: 1, sender: phone.device.id, after: 0, limit: 1 });
      expect((await sender.receive()).type, "reservation fence receipt").toBe("batch");
      // Independent integer clocks can tick in different phases. Exercise the
      // instant the monotonic clock advances but relay wall time has not.
      tick = 1;
      phase = "blob_put";
      await sender.blob("PUT", file, 0, chunk);
      phase = "blob_get";
      expect(await recipient.blob("GET", file, 0), "downloaded sealed chunk").toEqual(chunk);
      if (offset === 0) {
        phase = "session_expiry";
        tick = 600001;
        await expect(sender.send({ type: "fetch", epoch: 1, sender: phone.device.id, after: 0, limit: 1 })).rejects.toThrow("session_expired");
      }
    } catch (error) {
      const reason = error instanceof Error ? error.message : String(error);
      const failure = `mailbox_clock_tls_failed offset_ms=${offset} phase=${phase} reason=${reason.slice(0, 1024)}`;
      throw Error(failure, { cause: error });
    } finally {
      try {
        for (const client of clients) await client.close();
        await server?.stop(true);
      } finally {
        try { db?.close(); rmSync(dir, { recursive: true, force: true }); }
        finally { elapsedClock.mockRestore(); wallClock.mockRestore(); }
      }
    }
  });
}

test("blob proof lifetime stays bounded across independently rounded millisecond clocks", () => {
  for (const issued of [100999, 101000]) {
    let elapsed = 0;
    // The monotonic counter starts late in its millisecond; the wall counter
    // starts early. Both measure the same elapsed duration without any drift.
    const clock = new MailboxAuthClock(issued, issued + 60000, { id: "phase-clock", now: () => Math.floor(0.9 + elapsed) });
    for (const duration of [0, 0.2, 0.9, 1, 1.2, 59999.2]) {
      elapsed = duration;
      const relayNow = issued + Math.floor(0.1 + elapsed);
      const deadline = clock.blobDeadline(issued + 600000);
      expect(deadline).toBeGreaterThan(relayNow);
      expect(deadline).toBeLessThanOrEqual(relayNow + 60000);
      expect(clock.blobDeadline(relayNow + 10)).toBe(relayNow + 10);
    }
  }
});


test("clock tolerance stays bounded and session time does not follow wall time", () => {
  for (const now of [40000, 99000, 100000, 101000, 159999]) checkMailboxChallengeTime(100000, 160000, now);
  for (const now of [39999, 160001]) expect(() => checkMailboxChallengeTime(100000, 160000, now)).toThrow("challenge_clock_skew");
  expect(() => checkMailboxChallengeTime(100000, 160000, 160000)).toThrow("challenge_expired");
  for (const expires of [100000, 160001]) expect(() => checkMailboxChallengeTime(100000, expires, 100000)).toThrow("challenge_lifetime_invalid");
  let tick = 0;
  const clock = new MailboxAuthClock(100000, 160000, { id: "test-clock", now: () => tick });
  expect(clock.sessionDeadline(700900)).toBe(700000);
  expect(() => clock.sessionDeadline(760001)).toThrow("session_lifetime_invalid");
  tick = 60000;
  expect(() => clock.sessionDeadline(700000)).toThrow("session_lifetime_invalid");
  expect(clock.now()).toBe(160000);
});


test("boot diagnostics preserve fixed clock failure codes without native detail", () => {
  for (const reason of ["challenge_clock_skew", "challenge_expired", "challenge_lifetime_invalid", "session_lifetime_invalid", "session_expired"]) expect(bootErrorReason(Error(reason))).toBe(reason);
  expect(bootErrorReason(Error("private-clock-source-detail"))).toBe("native_error");
});
