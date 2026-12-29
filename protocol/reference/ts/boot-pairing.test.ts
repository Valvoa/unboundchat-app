// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { bootProofs, checkTranscript, verifyBootCommit, verifyBootProof } from "./boot-pairing";
import { unhex } from "./crypto";
const v = await Bun.file(new URL("../../vectors/boot-pairing-v1.json", import.meta.url)).json();
for (const row of v.peer_time_checks) test(`boot peer time: ${row.now}`, async () => {
  const work = verifyBootCommit(v.commit, unhex(v.secret), row.now);
  if (row.code) await expect(work).rejects.toMatchObject({ message: row.code, clockSkewMs: row.clockSkewMs });
  else await work;
});
test("boot_pairing_v1 frozen positive: exact transcript, role proofs and owner genesis", async () => {
  expect(await bootProofs(v.commit.transcript, Uint8Array.from(v.secret.match(/../g).map((x: string) => parseInt(x, 16))), v.now)).toEqual(v.proofs);
  await verifyBootCommit(v.commit, Uint8Array.from(v.secret.match(/../g).map((x: string) => parseInt(x, 16))), v.now);
});
for (const row of v.negative) test(`boot_pairing_v1 negative: ${row.id}`, async () => {
  const p = structuredClone(v.commit);
  if (row.path) { const path = row.path.split("."); let o: any = p; for (const part of path.slice(0, -1)) o = o[part]; o[path.at(-1)!] = row.value; }
  await expect(verifyBootCommit(p, new Uint8Array(Buffer.from(row.secret ?? v.secret, "hex")), row.now ?? v.now)).rejects.toThrow(row.code);
});
test("a copied secret can win first use; it is not VM attestation", async () => {
  // This positive is deliberate: secret possession is the accepted trust anchor.
  await verifyBootProof(v.commit, new Uint8Array(Buffer.from(v.secret, "hex")), v.now);
});
test("unknown transcript fields and unsupported delivery modes fail closed", () => {
  expect(() => checkTranscript({ ...v.commit.transcript, extra: true }, v.now)).toThrow("invalid_shape");
  const t = structuredClone(v.commit.transcript); t.setup.provider = "unsupported";
  expect(() => checkTranscript(t, v.now)).toThrow("invalid_shape");
});

test("manual delivery accepts an operation-bound setup without cloud facts", () => {
  const t = structuredClone(v.commit.transcript);
  t.setup.provider = "manual";
  t.setup.binding = `gw-byoc-${t.setup.operation_id}`;
  t.server_id = `manual-${t.setup.operation_id}`;
  expect(() => checkTranscript(t, v.now)).not.toThrow();
});
