// SPDX-License-Identifier: MIT
import { Database } from "bun:sqlite";
import { C, canonical, hex, parseCanonical, sha } from "./crypto";
import { bytes, device, exact, validateHeader, type Device, type Envelope } from "./wire";
export interface PairFrame {
  type: "pair";
  pair_id: string;
  envelope: Envelope;
}
interface PairRoute {
  binding: string;
  pair_id: string;
  connector: Device;
  expires: number;
  device: string | null;
}
/** Public bootstrap routing only. It cannot inspect a proof, derive a SAS, or authorize a device. */
export class BootstrapMailbox {
  readonly #listeners = new Map<string, Set<(frame: PairFrame) => void>>();
  constructor(readonly db: Database, readonly now = () => Date.now()) {
    db.exec(`CREATE TABLE IF NOT EXISTS mb_pair_routes(pair_id TEXT PRIMARY KEY,wire BLOB NOT NULL);
   CREATE TABLE IF NOT EXISTS mb_pair_packets(pair_id TEXT NOT NULL,id TEXT NOT NULL,hash TEXT NOT NULL,recipient TEXT NOT NULL,wire BLOB NOT NULL,PRIMARY KEY(pair_id,id));`);
  }
  provision(input: {
    binding: string;
    pair_id: string;
    connector: Device;
    expires: number;
  }): void {
    exact(input, ["binding", "pair_id", "connector", "expires"]);
    bytes(input.pair_id, 16);
    device(input.connector);
    if (input.expires <= this.now() || input.expires > this.now() + 600000)
      throw Error("pair_expired");
    const saved = this.db.query<{ wire: Uint8Array }, [string]>("SELECT wire FROM mb_pair_routes WHERE pair_id=?").get(input.pair_id);
    if (saved) {
      const { device: _, ...existing } = parseCanonical(saved.wire) as PairRoute;
      if (canonical(existing) !== canonical(input)) throw Error("idempotency_conflict");
      return;
    }
    this.db.query("INSERT INTO mb_pair_routes VALUES(?,?)").run(input.pair_id, C({ ...input, device: null }));
  }
  private route(pairId: string): PairRoute {
    const row = this.db.query("SELECT wire FROM mb_pair_routes WHERE pair_id=?").get(pairId) as {
      wire: Uint8Array;
    } | null;
    if (!row)
      throw Error("pair_used");
    const route = parseCanonical(row.wire) as PairRoute;
    if (this.now() >= route.expires)
      throw Error("pair_expired");
    return route;
  }
  publish(frame: PairFrame): void {
    const fresh = this.db.transaction(() => {
      exact(frame, ["type", "pair_id", "envelope"]);
      if (frame.type !== "pair")
        throw Error("invalid_shape");
      bytes(frame.pair_id, 16);
      const route = this.route(frame.pair_id), e = frame.envelope;
      exact(e, ["header", "wraps", "ciphertext", "signature"]);
      validateHeader(e.header);
      if (C(frame).length > 150000 || e.header.binding !== route.binding || e.header.epoch !== 1 || e.header.seq !== 1 || e.header.notify_class !== "silent" || e.header.bucket > 65536 || e.header.recipients.length !== 1 || e.wraps.length !== 1)
        throw Error("invalid_shape");
      const recipient = e.header.recipients[0]!, wrap = e.wraps[0]!;
      exact(wrap, ["id", "enc", "ct"]);
      bytes(wrap.enc, 32);
      bytes(wrap.ct, 48);
      bytes(e.ciphertext, e.header.bucket + 16);
      bytes(e.signature, 64);
      if (wrap.id !== recipient.id)
        throw Error("recipient_mismatch");
      if (e.header.sender === route.connector.id) {
        if (!route.device || recipient.id !== route.device)
          throw Error("forbidden");
      }
      else {
        if (recipient.id !== route.connector.id || recipient.key_id !== route.connector.key_id || route.device !== null && route.device !== e.header.sender)
          throw Error("forbidden");
        route.device = e.header.sender;
      }
      const wire = C(frame), hash = hex(sha(wire)), old = this.db.query("SELECT hash FROM mb_pair_packets WHERE pair_id=? AND id=?").get(frame.pair_id, e.header.id) as {
        hash: string;
      } | null;
      if (old) {
        if (old.hash !== hash)
          throw Error("idempotency_conflict");
        return false;
      }
      const used = this.db.query("SELECT COUNT(*) AS count,COALESCE(SUM(length(wire)),0) AS bytes FROM mb_pair_packets WHERE pair_id=?").get(frame.pair_id) as {
        count: number;
        bytes: number;
      };
      if (used.count >= 16 || used.bytes + wire.length > 1048576)
        throw Error("limit_exceeded");
      this.db.query("UPDATE mb_pair_routes SET wire=? WHERE pair_id=?").run(C(route), frame.pair_id);
      this.db.query("INSERT INTO mb_pair_packets VALUES(?,?,?,?,?)").run(frame.pair_id, e.header.id, hash, recipient.id, wire);
      return true;
    }).immediate();
    if (fresh)
      for (const listener of this.#listeners.get(`${frame.pair_id}_${frame.envelope.header.recipients[0]!.id}`) ?? [])
        listener(frame);
  }
  pending(pairId: string, recipient: string): PairFrame[] {
    this.route(pairId);
    return this.db.query<{
      wire: Uint8Array;
    }, [
      string,
      string
    ]>("SELECT wire FROM mb_pair_packets WHERE pair_id=? AND recipient=? ORDER BY rowid").all(pairId, recipient).map(row => parseCanonical(row.wire));
  }
  eraseBinding(binding: string): void {
    for (const row of this.db.query<{ pair_id: string; wire: Uint8Array }, []>("SELECT pair_id,wire FROM mb_pair_routes").all()) if (parseCanonical(row.wire).binding === binding) {
      this.db.query("DELETE FROM mb_pair_packets WHERE pair_id=?").run(row.pair_id);
      this.db.query("DELETE FROM mb_pair_routes WHERE pair_id=?").run(row.pair_id);
    }
  }
  subscribe(pairId: string, recipient: string, listener: (frame: PairFrame) => void): () => void {
    this.route(pairId);
    const key = `${pairId}_${recipient}`, listeners = this.#listeners.get(key) ?? new Set();
    listeners.add(listener);
    this.#listeners.set(key, listeners);
    return () => {
      listeners.delete(listener);
      if (!listeners.size)
        this.#listeners.delete(key);
    };
  }
  sweep(): void {
    this.db.transaction(() => {
      const routes = this.db.query<{
        pair_id: string;
        wire: Uint8Array;
      }, [
      ]>("SELECT pair_id,wire FROM mb_pair_routes").all();
      for (const row of routes) {
        const r = parseCanonical(row.wire);
        if (r.expires <= this.now())
          this.db.query("DELETE FROM mb_pair_packets WHERE pair_id=?").run(row.pair_id);
        if (r.expires + 600000 <= this.now())
          this.db.query("DELETE FROM mb_pair_routes WHERE pair_id=?").run(row.pair_id);
      }
    }).immediate();
  }
}
