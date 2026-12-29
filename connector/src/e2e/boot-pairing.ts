// SPDX-License-Identifier: MIT
import { logProtocolClockSkew } from "./protocol-time";
import { lstatSync, readFileSync, unlinkSync } from "node:fs";
import { C, canonical, cat, hex, random, sha, unhex, verify } from "./crypto";
import { bootstrapEnvelope, domain, exact, openBootstrap, type Envelope, type Identity, type DeviceList } from "./wire";
import { bootProofs, bootSignature, checkSetup, verifyBootCommit, type BootCommit, type BootProof, type BootSetup } from "./boot-protocol";
import type { E2EStore } from "./store";

/** Never expose arbitrary Error.message or native file paths to support logs. */
export function bootErrorReason(error: unknown): string {
  const allowed = new Set(["wrapping_key_recovery_failed", "invalid_checksum", "wrong_origin", "pair_expired", "clock_skew", "pair_used", "invalid_signature", "invalid_shape", "invalid_key", "untrusted_signer", "downgrade_refused", "limit_exceeded", "boot_input_required", "unsafe_boot_input", "enrollment_unknown", "boot_mailbox_rejected", "mailbox_timeout_unknown", "boot_registration_mismatch", "wrapping_key_missing", "unsafe_wrapping_key", "identity_missing", "hosted_required", "challenge_clock_skew", "challenge_expired", "challenge_lifetime_invalid", "session_lifetime_invalid", "session_expired"]);
  return error instanceof Error && allowed.has(error.message) ? error.message : "native_error";
}
export interface BootInput { setup: BootSetup; setup_signature: string; secret: string; candidate_token?: string }
interface State { setup: BootSetup; secret: string | null; candidate_token?: string | null; state: "pending" | "announced" | "paired" | "expired" | "cancelled"; proof?: BootProof; announcement?: Envelope; receipt?: Envelope; commit_hash?: string }
export interface BootServer { setup_hash: string; server_id: string; signature: string }
/** Protected state owns single use. This class never calls console confirmation. */
export class BootPairingSession {
  constructor(readonly store: E2EStore, readonly self: Identity, readonly binding: string, readonly log: (code: string, count?: number) => void, readonly now = Date.now) { this.expire(); }
  import(input: BootInput): void {
    this.log("boot_pairing_import_started");
    try {
      exact(input, ["setup", "setup_signature", "secret", ...input.candidate_token === undefined ? [] : ["candidate_token"]]); checkSetup(input.setup, this.now());
      if (input.candidate_token !== undefined && !/^[0-9a-f]{64}$/.test(input.candidate_token)) throw Error("invalid_shape");
      if (input.setup.binding !== this.binding || !/^[0-9a-f]{64}$/.test(input.secret) || !/^[0-9a-f]{128}$/.test(input.setup_signature) || !verify(unhex(input.setup.device.sign_key), cat(domain("boot-setup"), C(input.setup)), unhex(input.setup_signature))) throw Error("invalid_signature");
      this.store.transaction(() => {
        const old = this.store.get<State>(this.binding, "boot_pair");
        if (old) {
          if (old.state === "paired" || canonical(old.setup) !== canonical(input.setup) || old.secret !== input.secret || old.candidate_token !== input.candidate_token) throw Error("pair_used");
          return;
        }
        if (this.store.get(this.binding, "list")) throw Error("pair_used");
        this.store.put(this.binding, "boot_pair", "current", { setup: input.setup, secret: input.secret, ...(input.candidate_token === undefined ? {} : { candidate_token: input.candidate_token }), state: "pending" });
      });
      this.log("boot_pairing_import_ok");
    } catch (error) { this.log("boot_pairing_import_failed"); this.log(`boot_error_${bootErrorReason(error)}`); logProtocolClockSkew(error, this.log); throw error; }
  }
  state(): State {
    const state = this.store.get<State>(this.binding, "boot_pair"); if (!state) throw Error("pair_used"); return state;
  }
  expire(): void {
    const s = this.store.get<State>(this.binding, "boot_pair");
    if (s?.secret && this.now() >= s.setup.expires) { s.secret = null; delete s.candidate_token; s.state = "expired"; this.store.put(this.binding, "boot_pair", "current", s); this.log("boot_pairing_expired"); }
  }
  cancel(): void {
    const s = this.state(); if (["paired", "expired", "cancelled"].includes(s.state)) return;
    s.secret = null; delete s.candidate_token; s.state = "cancelled"; this.store.put(this.binding, "boot_pair", "current", s); this.log("boot_pairing_cancelled");
  }
  announce(server: BootServer): Envelope {
    this.log("boot_pairing_announce_started");
    try {
      const envelope = this.announceOnce(server);
      this.log("boot_pairing_announce_ok"); return envelope;
    } catch (error) {
      this.log("boot_pairing_announce_failed"); this.log(`boot_error_${bootErrorReason(error)}`); logProtocolClockSkew(error, this.log); throw error;
    }
  }
  private announceOnce(server: BootServer): Envelope {
    this.expire(); const s = this.state();
    if (!s.secret || !["pending", "announced"].includes(s.state)) throw Error("pair_used");
    exact(server, ["setup_hash", "server_id", "signature"]);
    const body = { setup_hash: server.setup_hash, server_id: server.server_id };
    if (server.setup_hash !== hex(sha(C(s.setup))) || !/^[0-9a-f]{128}$/.test(server.signature) || !verify(unhex(s.setup.device.sign_key), cat(domain("boot-server"), C(body)), unhex(server.signature))) throw Error("invalid_signature");
    if (s.proof) { if (s.proof.transcript.server_id !== server.server_id) throw Error("pair_used"); return s.announcement!; }
    const transcript = { setup: s.setup, server_id: server.server_id, connector: this.self.device, connector_nonce: hex(random(32)) };
    const secret = unhex(s.secret);
    try {
      const proof = bootProofs(transcript, secret, this.now());
      s.proof = { transcript, connector_proof: proof.connector_proof, connector_signature: bootSignature(transcript, this.self.signing) };
      s.announcement = bootstrapEnvelope(this.binding, { kind: "boot_pairing_v1", operation: "announce", body: s.proof }, this.self, s.setup.device);
      s.state = "announced"; this.store.put(this.binding, "boot_pair", "current", s); return s.announcement;
    } finally { secret.fill(0); }
  }
  receive(envelope: Envelope): Envelope {
    this.expire();
    this.log("boot_pairing_commit_started");
    try {
      return this.store.transaction(() => {
        const s = this.state();
        const p = openBootstrap(envelope, this.binding, this.self, s.setup.device);
        exact(p, ["kind", "operation", "body"]);
        if (p.kind !== "boot_pairing_v1" || p.operation !== "commit") throw Error("downgrade_refused");
        const commit = p.body as BootCommit, hash = hex(sha(C(commit)));
        if (s.state === "paired") { if (hash !== s.commit_hash) throw Error("pair_used"); this.log("boot_pairing_commit_ok"); return s.receipt!; }
        if (!s.secret || !s.proof || canonical(commit.transcript) !== canonical(s.proof.transcript)) throw Error("pair_used");
        const secret = unhex(s.secret);
        try { verifyBootCommit(commit, secret, this.now()); } finally { secret.fill(0); }
        this.store.install(commit.list, s.setup.owner_key);
        s.secret = null; delete s.candidate_token; s.state = "paired"; s.commit_hash = hash;
        s.receipt = bootstrapEnvelope(this.binding, { kind: "boot_pairing_v1", operation: "result", body: { transcript_hash: hex(sha(C(commit.transcript))), list: commit.list } }, this.self, s.setup.device);
        this.store.put(this.binding, "boot_pair", "current", s);
        this.log("boot_pairing_commit_ok"); return s.receipt;
      });
    } catch (error) {
      this.log("boot_pairing_commit_failed"); this.log(`boot_error_${bootErrorReason(error)}`); logProtocolClockSkew(error, this.log);
      if (this.store.get<State>(this.binding, "boot_pair")?.state !== "paired") this.cancel();
      throw error;
    }
  }
}
/** Read once; discard the raw source even if parsing/validation fails. */
export function readBootInput(path?: string, env: Record<string, string | undefined> = process.env): BootInput {
  let input: BootInput | undefined;
  consumeBootInput(path, value => { input = value; }, env);
  return input!;
}
/** Production import commits protected state before retiring the raw source. */
export function consumeBootInput(path: string | undefined, consume: (input: BootInput) => void, env: Record<string, string | undefined> = process.env): void {
  const raw = env.UNBOUND_BOOT_PAIR;
  delete env.UNBOUND_BOOT_PAIR;
  try {
    if (path && raw !== undefined || !path && raw === undefined) throw Error("boot_input_required");
    if (path) {
      const st = lstatSync(path);
      if (!st.isFile() || st.isSymbolicLink() || st.mode & 0o077 || st.uid !== process.getuid?.() || st.size > 16384) throw Error("unsafe_boot_input");
    }
    const text = path ? readFileSync(path, "utf8") : raw!;
    if (Buffer.byteLength(text) > 16384) throw Error("limit_exceeded");
    consume(JSON.parse(text) as BootInput);
  } finally { if (path) unlinkSync(path); }
}
export type { BootSetup, BootProof, BootCommit, DeviceList };
