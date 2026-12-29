// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import * as code from "../../src/e2e/trusted-add-code-wire";
import { C, hex, hpkeOpen, unhex } from "../../src/e2e/crypto";
import { unpad } from "../../src/e2e/wire";
const v = await Bun.file(new URL("../../../protocol/vectors/trusted-add-code-v1.json", import.meta.url)).json();

test("connector r6 reproduces code, KDF, commitment, transcript and pair values", () => {
  for (const c of v.codes) {
    expect(code.codeFromEntropy(unhex(c.entropy))).toBe(c.canonical);
    expect(code.parseCode(c.canonical)).toEqual({ canonical: c.canonical, locator: c.locator, secret: c.secret, display: c.display });
  }
  expect(code.parseCode(v.code.normalized_input).canonical).toBe(v.code.canonical);
  for (const r of v.records) {
    expect(hex(code.deriveCodeKey(v.code.canonical, r.context))).toBe(r.key);
    expect(code.openCodeRecord(v.code.canonical, r.record, r.ticket.origin, v.now)).toEqual(r.ticket);
    expect(code.sealCodeRecord(v.code.canonical, r.ticket, unhex(r.record.nonce))).toEqual(r.record);
  }
  expect(hex(code.codeKdfContext(v.code.canonical, v.kdf.context))).toBe(v.kdf.canonical);
  expect(hex(code.deriveCodeKey(v.code.canonical, v.kdf.context))).toBe(v.kdf.key);
  expect(code.createCommitment(v.offer_base, v.connector_nonce)).toBe(v.offer.body.sas_commitment);
  expect(code.codeTranscript(v.offer, v.device, v.device_nonce, v.connector_nonce)).toEqual(v.transcript);
  expect(code.codePairValues(v.transcript, v.offer.body.invitation.body.qr.secret)).toEqual(v.values);
  expect(code.ticketRequestProof(v.ticket.ticket_key, v.signatures.find((s: any) => s.kind === "ticket-redeem-signature").message.body)).toBe(v.ticket_proof);
  expect(code.ticketResultMac(v.ticket.ticket_key, v.ticket_result_body)).toBe(v.ticket_result_mac);
});
for (const s of v.signatures) test(`connector r6 signature vector: ${s.id}`, () => {
  const kind = s.kind as code.SignatureKind;
  expect(hex(code.codeSignaturePayload(kind, s.message.body, s.proof))).toBe(s.payload);
  expect(hex(C(s.message.body))).toBe(s.canonical);
  expect(code.codeHash(s.message)).toBe(s.hash);
  code.verifyCodeMessage(kind, s.message, s.public_key, s.proof);
  expect(code.signCodeMessage(kind, s.message.body, unhex(v.seeds[s.signer]), s.proof)).toEqual(s.message);
});
for (const p of v.hpke) test(`connector r6 HPKE vector: ${p.id}`, () => {
  const ctx = p.id === "survivor_evidence" ? code.survivorHpkeContext(p.request) : code.ticketHpkeContext(p.direction, p.ticket_hash, p.header);
  expect(hex(ctx.info)).toBe(p.info); expect(hex(ctx.aad)).toBe(p.aad);
  const plain = hpkeOpen(unhex(p.recipient_seed), unhex(p.enc), ctx.info, ctx.aad, unhex(p.ciphertext));
  expect(plain.length).toBe(p.bucket); expect(unpad(plain)).toEqual(p.plaintext);
});
for (const n of v.negative) test(`connector r6 rejects vector: ${n.id}`, () => {
  const reject = () => {
    switch (n.operation) {
      case "parse": return code.parseCode(n.input);
      case "record": return code.openCodeRecord(v.code.canonical, n.record ?? v.record, n.origin ?? v.ticket.origin, n.now ?? v.now);
      case "commitment": return code.verifyCommitment(n.offer ?? v.offer, n.nonce ?? n.connector_nonce);
      case "comparison": return code.verifyComparison(n.message, v.offer, v.transcript, v.now);
      case "approval": return code.verifyApproval(n.message, n.comparison ?? v.comparison, v.offer, v.transcript, v.now);
      case "terminal": return code.verifyTerminalReceipt(n.message, v.plan, v.offer.body.invitation.body.qr.connector_sign);
      default: throw Error("unknown_vector");
    }
  };
  if (n.source_plan) code.verifyTerminalReceipt(n.message, n.source_plan, v.offer.body.invitation.body.qr.connector_sign);
  if (n.error) expect(reject).toThrow(n.error);
  else expect(reject).toThrow();
});
