// SPDX-License-Identifier: MIT
// Local Dart cross-stack harness. Input is private stdin; stdout has only sealed
// packets and public signed results. Never stringify the input or exceptions.
import { Database } from "bun:sqlite";
import { join } from "node:path";
import { BootPairingSession } from "../src/e2e/boot-pairing";
import { E2EStore } from "../src/e2e/store";
import { createIdentity, loadIdentity, saveIdentity } from "../src/e2e/pairing";
import { C, cat, hex, sha, sign } from "../src/e2e/crypto";
import { bootstrapEnvelope, domain } from "../src/e2e/wire";
const request = JSON.parse(await Bun.stdin.text());
const db = new Database(join(request.directory, "connector.sqlite"));
const store = new E2EStore(db, new Uint8Array(32).fill(42));
try {
  const binding = request.input.setup.binding;
  const self = store.get(binding, "identity") ? loadIdentity(store, binding) : createIdentity();
  if (!store.get(binding, "identity")) saveIdentity(store, binding, self);
  const session = new BootPairingSession(store, self, binding, () => {}, () => request.now);
  if (!store.get(binding, "boot_pair")) session.import(request.input);
  let envelope = request.commit ? session.receive(request.commit) : session.announce(request.server);
  if (request.junk) {
    if (request.junk === "shape" || request.junk === "proof") {
      const proof = structuredClone(session.state().proof!);
      if (request.junk === "shape") Reflect.set(proof.transcript, "setup", null);
      else proof.connector_proof = "00".repeat(32);
      envelope = bootstrapEnvelope(binding, { kind: "boot_pairing_v1", operation: "announce", body: proof }, self, request.input.setup.device);
    } else {
      const { signature, ...unsigned } = envelope;
      if (request.junk === "wrap") unsigned.wraps[0]!.ct = "00".repeat(48);
      else unsigned.ciphertext = "00".repeat(unsigned.header.bucket + 16);
      envelope = { ...unsigned, signature: hex(sign(self.signing, cat(domain("envelope"), C(unsigned)))) };
    }
  }
  process.stdout.write(JSON.stringify({ connector: self.device, envelope }));
} catch (error) { process.stderr.write("boot_bridge_failed\n"); process.exitCode = 1; }
finally { store.destroy(); db.close(); }
