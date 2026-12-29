// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { verifyInvitation } from "../../src/e2e/trusted-add";
import { pairing } from "../../src/e2e/wire";
import { checkSetup } from "../../src/e2e/boot-protocol";
import { decodeManualPairingCode } from "../../src/e2e/manual-code";
import { unhex } from "../../src/e2e/crypto";
import { checkDesktopSetup, DesktopCipher } from "../../../protocol/reference/ts/desktop-stream";
import { Database } from "bun:sqlite";
import { E2EStore } from "../../src/e2e/store";
import { BootPairingSession } from "../../src/e2e/boot-pairing";

const vectors = await Bun.file(new URL('../../../protocol/vectors/e2e-v1.json', import.meta.url)).json();
const trusted = await Bun.file(new URL('../../../protocol/vectors/trusted-add-v1.json', import.meta.url)).json();
const boot = await Bun.file(new URL('../../../protocol/vectors/boot-pairing-v1.json', import.meta.url)).json();
const manual = await Bun.file(new URL('../../../protocol/vectors/manual-pairing-v1.json', import.meta.url)).json();
const desktop = await Bun.file(new URL('../../../protocol/vectors/desktop-stream-v1.json', import.meta.url)).json();
const invite = trusted.positive[0].invitation, p = vectors.pairing;
const checks = [
  { name: 'invitation', issued: invite.body.qr.issued, expires: invite.body.qr.expires, check: async (now: number) => { verifyInvitation(invite, now); } },
  { name: 'boot setup', issued: boot.commit.transcript.setup.issued, expires: boot.commit.transcript.setup.expires, check: async (now: number) => { checkSetup(boot.commit.transcript.setup, now); } },
  // The clipboard carries no issued field; its ten-minute upper bound implies it.
  { name: 'manual code', issued: manual.value.expires - 600000, expires: manual.value.expires, check: async (now: number) => { await decodeManualPairingCode(manual.code, now); } },
  { name: 'desktop setup', issued: desktop.setup.body.issued, expires: desktop.setup.body.expires, check: async (now: number) => { checkDesktopSetup(desktop.setup, { ...desktop.context, now }); } },
  { name: 'desktop cipher', issued: desktop.setup.body.issued, expires: desktop.setup.body.expires, check: async (now: number) => {
    const cipher = await DesktopCipher.create(desktop.setup.body, unhex(desktop.seeds.stream_key), 'phone');
    try { await cipher.seal(Uint8Array.of(1), { ...desktop.context, now }); }
    finally { cipher.destroy(); }
  } },
];
for (const c of checks) {
  test(`${c.name}: accepts 800 ms and exactly 60 s future issuance`, async () => {
    await c.check(c.issued - 800);
    await c.check(c.issued - 60000);
  });
  test(`${c.name}: rejects 61 s future issuance with numeric diagnostic`, async () => {
    await expect(c.check(c.issued - 61000)).rejects.toMatchObject({ message: 'clock_skew', clockSkewMs: 61000 });
  });
  test(`${c.name}: expiry has no grace`, async () => {
    await expect(c.check(c.expires)).rejects.toThrow(c.name.startsWith('desktop') ? 'stream_expired' : 'pair_expired');
  });
}
test('invitation and boot windows cannot be inverted or extended', () => {
  for (const delta of [0, 600001]) {
    const changed = structuredClone(invite); changed.body.qr.expires = changed.body.qr.issued + delta;
    expect(() => verifyInvitation(changed, changed.body.qr.issued)).toThrow('pair_expired');
  }
  const s = structuredClone(boot.commit.transcript.setup); s.expires = s.issued + 1800001;
  expect(() => checkSetup(s, s.issued)).toThrow('pair_expired');
});
test('boot import logs the fixed skew reason and numeric delta without capability content', () => {
  const db = new Database(':memory:'), store = new E2EStore(db, new Uint8Array(32).fill(7));
  const logs: { code: string; count: number | undefined }[] = [];
  const t = boot.commit.transcript;
  const session = new BootPairingSession(store, {
    device: t.connector, signing: unhex(boot.fixture_seeds.connector), encryption: unhex(boot.fixture_seeds.connector),
  }, t.setup.binding, (code, count) => logs.push({ code, count }), () => t.setup.issued - 61000);
  try {
    expect(() => session.import({ setup: t.setup, setup_signature: '00'.repeat(64), secret: boot.secret })).toThrow('clock_skew');
    expect(logs).toContainEqual({ code: 'boot_pairing_import_failed', count: undefined });
    expect(logs).toContainEqual({ code: 'boot_error_clock_skew', count: undefined });
    expect(logs).toContainEqual({ code: 'clock_skew_ms', count: 61000 });
    expect(JSON.stringify(logs)).not.toContain(boot.secret);
  } finally { store.destroy(); db.close(); }
});

for (const rollback of [1000, 30000, 60000]) test(`self-issued pairing rejects ${rollback} ms rollback`, () => {
  expect(() => pairing(p.transcript, unhex(p.secret), p.transcript.issued - rollback)).toThrow('pair_expired');
  expect(pairing(p.transcript, unhex(p.secret), p.transcript.issued).sas).toBe(p.sas);
});

for (const rollback of [1000, 30000, 60000]) test(`self-issued invitation rejects ${rollback} ms rollback`, () => {
  expect(() => verifyInvitation(invite, invite.body.qr.issued - rollback, "self")).toThrow('pair_expired');
});
