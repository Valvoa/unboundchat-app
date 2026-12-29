// SPDX-License-Identifier: MIT
import { test, expect } from "bun:test";
import { Database } from "bun:sqlite";
import { C, hex, random, publicKey, sign, cat } from "../../src/e2e/crypto";
import { E2EStore } from "../../src/e2e/store";
import { createIdentity, PairingSessions } from "../../src/e2e/pairing";
import { bootstrapEnvelope, domain, openBootstrap, pairing } from "../../src/e2e/wire";
test("bad pairing proof and console cancellation erase the durable one-use secret", () => {
  const db = new Database(":memory:"), store = new E2EStore(db, random(32)), connector = createIdentity(), device = createIdentity(), binding = "gw-pair-security", owner = random(32);
  try {
    const sessions = new PairingSessions(store, binding, connector), qr = sessions.offer("https://127.0.0.1/e2e/v1"), packet = (operation: string, body: unknown) => bootstrapEnvelope(binding, { kind: "pair", operation, body }, device, connector.device);
    const response = sessions.receive(qr.pair_id, packet("hello", { device: device.device, device_nonce: hex(random(32)), owner_key: hex(publicKey("Ed25519", owner)) }))!;
    const challenge = openBootstrap(response, binding, device, connector.device).body, transcript = challenge.transcript, proof = pairing(transcript, new Uint8Array(32), Date.now());
    expect(() => sessions.receive(qr.pair_id, packet("proof", { transcript, device_proof: proof.device_proof, connector_proof: challenge.connector_proof, connector_signature: challenge.connector_signature, device_signature: hex(sign(device.signing, cat(domain("pair-transcript"), C(transcript)))) }))).toThrow("invalid_signature");
    expect(store.get<any>(binding, "pair", qr.pair_id).secret).toBeNull();
    expect(sessions.status(qr.pair_id).state).toBe("cancelled");
    const cancelled = sessions.offer("https://127.0.0.1/e2e/v1");
    sessions.cancel(cancelled.pair_id);
    expect(store.get<any>(binding, "pair", cancelled.pair_id).secret).toBeNull();
    expect(() => sessions.offer("http://127.0.0.1/e2e/v1")).toThrow("invalid_shape");
    expect(() => sessions.offer("https://127.0.0.1/e2e/v1", false, 600001)).toThrow("pair_expired");
  }
  finally {
    store.destroy();
    db.close();
  }
});
