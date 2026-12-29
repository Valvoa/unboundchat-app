// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { checkDesktopSetup, createDesktopSetup, DesktopCipher, openDesktopSetup } from "./desktop-stream";
import { pairing } from "./protocol";
import { verifyBootCommit, verifyBootProof } from "./boot-pairing";
import { verifyInvitation } from "./trusted-add";
import { unhex } from "./crypto";

const desktop = await Bun.file(new URL("../../vectors/desktop-stream-v1.json", import.meta.url)).json();
const boot = await Bun.file(new URL("../../vectors/boot-pairing-v1.json", import.meta.url)).json();
const { pairing: pair } = await Bun.file(new URL("../../vectors/e2e-v1.json", import.meta.url)).json();
const trusted = await Bun.file(new URL("../../vectors/trusted-add-v1.json", import.meta.url)).json();
for (const rollback of [1000, 30000, 60000]) {
  test(`self-issued invitation rejects ${rollback} ms rollback`, async () => {
    const invitation = trusted.positive[0].invitation;
    const now = invitation.body.qr.issued - rollback;
    await expect(verifyInvitation(invitation, now, "self")).rejects.toThrow("pair_expired");
    await verifyInvitation(invitation, now);
  });
  test(`self-issued desktop setup rejects ${rollback} ms rollback`, async () => {
    const context = { ...desktop.context, now: desktop.setup.body.issued - rollback };
    await expect(createDesktopSetup(desktop.setup.body, context, unhex(desktop.seeds.connector_sign))).rejects.toThrow("stream_expired");
    expect(() => checkDesktopSetup(desktop.setup, context, "self")).toThrow("stream_expired");
  });
  test(`self-issued connector cipher rejects ${rollback} ms rollback in both directions`, async () => {
    const connector = await DesktopCipher.create(desktop.setup.body, unhex(desktop.seeds.stream_key), "connector");
    const phone = await DesktopCipher.create(desktop.setup.body, unhex(desktop.seeds.stream_key), "phone");
    const context = { ...desktop.context, now: desktop.setup.body.issued - rollback };
    try {
      const incoming = await phone.seal(Uint8Array.of(1), desktop.context);
      await expect(connector.seal(Uint8Array.of(1), context)).rejects.toThrow("stream_expired");
      await expect(connector.open(incoming, context)).rejects.toThrow("stream_expired");
      // Rejection cannot consume either sequence; clock correction resumes it.
      const outgoing = await connector.seal(Uint8Array.of(1), desktop.context);
      expect(outgoing.header.sequence).toBe(1);
      expect(await phone.open(outgoing, context)).toEqual(Uint8Array.of(1));
      expect(await connector.open(incoming, desktop.context)).toEqual(Uint8Array.of(1));
    } finally { connector.destroy(); phone.destroy(); }
  });
  test(`reference pairing distinguishes issuer and peer at ${rollback} ms`, async () => {
    const now = pair.transcript.issued - rollback;
    await expect(pairing(pair.transcript, unhex(pair.secret), now, "self")).rejects.toThrow("pair_expired");
    expect(await pairing(pair.transcript, unhex(pair.secret), now)).toMatchObject({ sas: pair.sas });
  });
  test(`phone verifies its own boot setup strictly at ${rollback} ms`, async () => {
    const now = boot.commit.transcript.setup.issued - rollback;
    await expect(verifyBootProof(boot.commit, unhex(boot.secret), now)).rejects.toThrow("pair_expired");
    await verifyBootCommit(boot.commit, unhex(boot.secret), now);
  });
  test(`phone accepts peer desktop setup and cipher at ${rollback} ms`, async () => {
    const context = { ...desktop.context, now: desktop.setup.body.issued - rollback };
    const key = await openDesktopSetup(desktop.setup, context, unhex(desktop.seeds.phone_enc));
    const phone = await DesktopCipher.create(desktop.setup.body, key, "phone");
    try { expect((await phone.seal(Uint8Array.of(1), context)).header.sequence).toBe(1); }
    finally { phone.destroy(); key.fill(0); }
  });
}
