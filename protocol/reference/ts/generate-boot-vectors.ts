// SPDX-License-Identifier: MIT
import { C, cat, hex, publicKey, sign, unhex } from "./crypto";
import { domain, signList, type Device } from "./protocol";
import { bootProofs, bootSignature, type BootTranscript } from "./boot-pairing";
const deviceSeed = unhex("11".repeat(32)), connectorSeed = unhex("22".repeat(32)), ownerSeed = unhex("33".repeat(32));
async function descriptor(seed: Uint8Array, id: string, admin: boolean): Promise<Device> { return { id: id.repeat(16), key_id: (admin ? "a1" : "b1").repeat(16), sign_key: hex(await publicKey("Ed25519", seed)), enc_key: hex(await publicKey("X25519", seed)), admin }; }
const now = 1792584000000, device = await descriptor(deviceSeed, "a0", true), connector = await descriptor(connectorSeed, "b0", false);
const transcript: BootTranscript = { setup: { extension: "boot_pairing_v1", mode: "e2e_v1", url: "wss://mailbox.example/e2e/v1", operation_id: "c0".repeat(16), binding: "gw-boot-vector", pair_id: "d0".repeat(16), issued: now, expires: now + 600000, owner_key: hex(await publicKey("Ed25519", ownerSeed)), device, device_nonce: "e0".repeat(32), provider: "hetzner" }, server_id: "42", connector, connector_nonce: "f0".repeat(32) };
const secret = "44".repeat(32), proofs = await bootProofs(transcript, unhex(secret), now, "self");
const body = { v: 1 as const, binding: transcript.setup.binding, epoch: 1, previous: "00".repeat(32), owner_key: transcript.setup.owner_key, connector, devices: [device] };
const commit = { transcript, connector_proof: proofs.connector_proof, connector_signature: await bootSignature(transcript, connectorSeed), device_proof: proofs.device_proof, device_signature: await bootSignature(transcript, deviceSeed), list: await signList(body, "owner", ownerSeed) };
const negative = [
 { id: "expired", now: now + 600000, code: "pair_expired" },
 { id: "wrong_secret", secret: "55".repeat(32), code: "invalid_signature" },
 ...["operation_id", "pair_id", "device_nonce", "owner_key"].map(k => ({ id: `changed_${k}`, path: `transcript.setup.${k}`, value: (k.endsWith("id") ? "88".repeat(16) : "88".repeat(32)), code: "invalid_signature" })),
 { id: "changed_url", path: "transcript.setup.url", value: "wss://other.example/e2e/v1", code: "invalid_signature" },
 { id: "changed_provider", path: "transcript.setup.provider", value: "digitalOcean", code: "invalid_signature" },
 { id: "changed_server", path: "transcript.server_id", value: "43", code: "invalid_signature" },
 { id: "changed_expiry", path: "transcript.setup.expires", value: now + 599999, code: "invalid_signature" },
 { id: "role_swap", path: "connector_proof", value: proofs.device_proof, code: "invalid_signature" },
 { id: "manual_pair_confusion", path: "transcript.setup.extension", value: "pair", code: "downgrade_refused" },
 { id: "non_owner_list", path: "list.signer", value: device.id, code: "list_rollback" },
 { id: "changed_phone", path: "transcript.setup.device.enc_key", value: "99".repeat(32), code: "invalid_signature" }
];
await Bun.write(new URL("../../vectors/boot-pairing-v1.json", import.meta.url), JSON.stringify({ now, secret, fixture_seeds: { device: hex(deviceSeed), connector: hex(connectorSeed), owner: hex(ownerSeed) }, proofs, commit, negative, peer_time_checks: [{ now: now - 800 }, { now: now - 60000 }, { now: now - 61000, code: "clock_skew", clockSkewMs: 61000 }] }, null, 2) + "\n");
