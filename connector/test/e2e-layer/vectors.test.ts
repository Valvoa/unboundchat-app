// SPDX-License-Identifier: MIT
import { test, expect } from "bun:test";
import { C, canonical, parseCanonical, utf8, hex, unhex, cat, hpkeContext, hpkeNonce, hpkeExport, aesSeal, aesOpen, hpkeOpen, verify, dh, sha } from "../../src/e2e/crypto";
import { domain, verifyList, openEnvelope, pairing, mediaOpen, mediaSeal } from "../../src/e2e/wire";
const f = await Bun.file(new URL("../fixtures/protocol/e2e-v1.json", import.meta.url)).json();
const rfc = await Bun.file(new URL("../fixtures/protocol/rfc9180-0020-0001-0002.json", import.meta.url)).json();
test("RFC 9180 base suite: intermediates, 257 records, exports", async () => {
  const v = rfc.find((x: any) => x.mode === 0);
  const c = await hpkeContext(unhex(v.skEm), unhex(v.pkRm), unhex(v.enc), unhex(v.pkRm), unhex(v.info));
  for (const [actual, expected] of [[c.shared, v.shared_secret], [c.context, v.key_schedule_context], [c.secret, v.secret], [c.key, v.key], [c.nonce, v.base_nonce], [c.exporter, v.exporter_secret]])
    expect(hex(actual as Uint8Array)).toBe(expected);
  for (let i = 0; i < v.encryptions.length; i++) {
    const e = v.encryptions[i], nonce = hpkeNonce(c.nonce, BigInt(i));
    expect(hex(nonce)).toBe(e.nonce);
    expect(hex(await aesSeal(c.key, nonce, unhex(e.aad), unhex(e.pt)))).toBe(e.ct);
    expect(hex(await aesOpen(c.key, nonce, unhex(e.aad), unhex(e.ct)))).toBe(e.pt);
  }
  const e = v.encryptions[0];
  expect(hex(await hpkeOpen(unhex(v.skRm), unhex(v.enc), unhex(v.info), unhex(e.aad), unhex(e.ct)))).toBe(e.pt);
  for (const e of v.exports)
    expect(hex(await hpkeExport(c.exporter, unhex(e.exporter_context), e.L))).toBe(e.exported_value);
});
test("owner chain, all recipients, signed negative envelopes, canonical bytes, pairing, media", async () => {
  await verifyList(f.list, f.list.body.owner_key);
  await verifyList(f.revocation, f.list.body.owner_key, f.list);
  await expect(async () => verifyList(f.adminList, f.list.body.owner_key, f.list)).toThrow("untrusted_signer");
  await expect(async () => verifyList(f.list, f.list.body.owner_key, f.revocation)).toThrow(f.rollback.error);
  for (const v of f.envelopes)
    for (const r of v.envelope.header.recipients) {
      const sk = r.id === f.list.body.connector.id ? f.keys.connector_enc_seed : f.keys.devices.find((d: any) => d.id === r.id).enc_seed;
      expect(await openEnvelope(v.envelope, r.id, unhex(sk), v.list ?? f.list)).toEqual(v.payload);
    }
  for (const v of f.negativeEnvelopes)
    await expect(async () => openEnvelope(v.envelope, f.list.body.devices[0].id, unhex(f.keys.devices[0].enc_seed), f.list)).toThrow(v.error);
  for (const v of f.canonicalNegative)
    expect(() => parseCanonical(unhex(v.hex))).toThrow();
  const p = f.pairing;
  expect(await pairing(p.transcript, unhex(p.secret), p.now)).toEqual({ hash: p.hash, device_proof: p.device_proof, connector_proof: p.connector_proof, sas: p.sas });
  for (const role of ["device", "connector"])
    expect(await verify(unhex(role === "device" ? p.transcript.device.sign_key : p.transcript.connector_sign), cat(domain("pair-transcript"), C(p.transcript)), unhex(p.signatures[role]))).toBe(true);
  await expect(async () => pairing(p.transcript, unhex(p.secret), p.transcript.expires)).toThrow("pair_expired");
  for (let i = 0; i < f.media.manifest.chunks; i++) {
    const plain = await mediaOpen(f.media.manifest, i, unhex(f.media.ciphertexts[i]));
    expect(Array.from(plain)).toEqual(Array.from({ length: plain.length }, (_, j) => (i * 65536 + j) % 251));
  }
  for (const v of f.mediaBoundaries.vectors)
    expect(hex(await sha(await mediaOpen(f.mediaBoundaries.manifest, v.index, unhex(v.ciphertext))))).toBe(v.sha256);
  for (const r of f.newEpoch.seeds)
    expect(await openEnvelope(f.newEpoch.envelope, r.id, unhex(r.seed), f.newEpoch.list)).toEqual(f.newEpoch.payload);
  const empty = { ...f.media.manifest, size: 0, chunks: 1 };
  expect((await mediaOpen(empty, 0, await mediaSeal(empty, 0, new Uint8Array()))).length).toBe(0);
  expect(canonical({ b: "Ž 👋", a: 1 })).toBe('{"a":1,"b":"Ž 👋"}');
  for (const s of ['{"a":1,"a":1}', '{ "a":1}', '{"a":-1}', '{"a":1.2}', '{"a":"\\ud800"}'])
    expect(() => parseCanonical(utf8(s))).toThrow();
  await expect(async () => dh(new Uint8Array(32).fill(17), new Uint8Array(32))).toThrow();
});
