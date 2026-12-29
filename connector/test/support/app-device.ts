// SPDX-License-Identifier: MIT
import { expect } from "bun:test";
import * as c from "./crypto";
import * as p from "./protocol";

export class AppSocket {
  readonly ws: WebSocket;
  private frames: any[] = [];
  private waiters: { resolve: (value: any) => void; reject: (error: Error) => void; timer: ReturnType<typeof setTimeout> }[] = [];
  constructor(url: string, cert: string, route: object) {
    this.ws = new WebSocket(url, { tls: { ca: cert }, headers: { "unbound-route": Buffer.from(c.C(route)).toString("base64url") } });
    this.ws.onmessage = event => { const frame = c.parseCanonical(c.utf8(String(event.data))), next = this.waiters.shift(); if (next) { clearTimeout(next.timer); next.resolve(frame); } else this.frames.push(frame); };
    const fail = () => { for (const waiter of this.waiters.splice(0)) { clearTimeout(waiter.timer); waiter.reject(Error("app_socket_closed")); } };
    this.ws.onclose = fail; this.ws.onerror = fail;
  }
  async opened() { if (this.ws.readyState === WebSocket.OPEN) return; await new Promise<void>((resolve, reject) => { this.ws.addEventListener("open", () => resolve(), { once: true }); this.ws.addEventListener("error", () => reject(Error("app_socket_failed")), { once: true }); }); }
  send(frame: unknown) { this.ws.send(c.canonical(frame)); }
  next(): Promise<any> { if (this.frames.length) return Promise.resolve(this.frames.shift()); return new Promise((resolve, reject) => { const timer = setTimeout(() => { this.waiters = this.waiters.filter(w => w.timer !== timer); reject(Error("app_frame_timeout")); }, 15000); this.waiters.push({ resolve, reject, timer }); }); }
  close() { this.ws.close(); }
}

/** Every app-side key, proof, envelope and file chunk uses the frozen reference. */
export class AppDevice {
  readonly signing = c.random(32);
  readonly encryption = c.random(32);
  readonly owner = c.random(32);
  device!: p.Device;
  list!: p.DeviceList;
  socket!: AppSocket;
  scope: any;
  session = "";
  expires = 0;
  sequence = 0;
  through = 0;
  readonly messages: any[] = [];
  /** Envelope headers, index-aligned with `messages`. */
  readonly headers: p.Envelope["header"][] = [];
  constructor(readonly url: string, readonly cert: string, readonly binding: string) {}
  async init() { this.device = { id: c.hex(c.random(16)), key_id: c.hex(c.random(16)), sign_key: c.hex(await c.publicKey("Ed25519", this.signing)), enc_key: c.hex(await c.publicKey("X25519", this.encryption)), admin: true }; return this; }
  private async packet(payload: unknown, list = this.list, seq = ++this.sequence): Promise<p.Envelope> {
    let bucket = 1024; while (c.C(payload).length + 4 > bucket) bucket *= 2;
    return p.buildEnvelope({ v: 1, mode: "e2e_v1", binding: this.binding, epoch: list.body.epoch, sender: this.device.id, seq, id: c.hex(c.random(16)), time: Date.now(), notify_class: "silent", bucket, nonce: c.hex(c.random(12)), recipients: [{ id: list.body.connector.id, key_id: list.body.connector.key_id }] }, payload, list, this.signing);
  }
  async pair(qr: any, consoleConfirm: (sas: string) => Promise<void>) {
    const connector = { id: qr.connector_id, key_id: qr.connector_key_id, sign_key: qr.connector_sign, enc_key: qr.connector_enc, admin: false };
    const bootstrap = { body: { v: 1, binding: this.binding, epoch: 1, previous: "00".repeat(32), owner_key: c.hex(await c.publicKey("Ed25519", this.owner)), connector, devices: [this.device] }, signer: "owner", signature: "" } as p.DeviceList;
    const socket = new AppSocket(this.url, this.cert, { binding: this.binding, endpoint: this.device.id, pair_id: qr.pair_id });
    await socket.opened();
    const send = async (operation: string, body: unknown) => socket.send({ type: "pair", pair_id: qr.pair_id, envelope: await this.packet({ kind: "pair", operation, body }, bootstrap, 1) });
    const open = async () => p.openEnvelope((await socket.next()).envelope, this.device.id, this.encryption, bootstrap);
    try {
      await send("hello", { device: this.device, device_nonce: c.hex(c.random(32)), owner_key: bootstrap.body.owner_key });
      const challenge = await open(), transcript = challenge.body.transcript, proof = await p.pairing(transcript, c.unhex(qr.secret), Date.now());
      expect(await c.verify(c.unhex(connector.sign_key), c.cat(p.domain("pair-transcript"), c.C(transcript)), c.unhex(challenge.body.connector_signature))).toBe(true);
      await send("proof", { transcript, device_proof: proof.device_proof, connector_proof: challenge.body.connector_proof, device_signature: c.hex(await c.sign(this.signing, c.cat(p.domain("pair-transcript"), c.C(transcript)))), connector_signature: challenge.body.connector_signature });
      await send("confirm", { pair_id: qr.pair_id, transcript_hash: proof.hash, confirmed: true });
      await consoleConfirm(proof.sas);
      const candidate = await open();
      this.list = await p.signList(candidate.body.body, "owner", this.owner);
      await send("commit", { pair_id: qr.pair_id, transcript_hash: proof.hash, list: this.list });
      expect((await open()).body).toEqual(this.list);
      await p.verifyList(this.list, bootstrap.body.owner_key);
    } finally { socket.close(); }
  }
  async connect() {
    this.socket = new AppSocket(this.url, this.cert, { binding: this.binding, endpoint: this.device.id }); await this.socket.opened();
    const challenge = await this.socket.next(), body = challenge.body;
    expect(body.binding).toBe(this.binding); expect(body.endpoint).toBe(this.device.id); expect(body.origin).toBe(this.url.replace(/^wss:/, "https:").replace(/\/e2e\/v1$/, ""));
    this.socket.send({ type: "auth", provider: "device-key", challenge: body, signature: c.hex(await c.sign(this.signing, c.cat(p.domain("transport-auth"), c.C(body)))), token: null });
    const auth = await this.socket.next(); expect(auth.type).toBe("authenticated"); this.session = auth.session; this.expires = auth.expires;
  }
  async fetch() {
    this.socket.send({ type: "fetch", epoch: this.list.body.epoch, sender: this.list.body.connector.id, after: this.through, limit: 100 });
    const batch = await this.socket.next(); expect(batch.type).toBe("batch");
    for (const envelope of batch.envelopes) {
      expect(envelope.header.seq).toBe(this.through + 1);
      const message = await p.openEnvelope(envelope, this.device.id, this.encryption, this.list); this.through++;
      this.headers.push(envelope.header);
      if (message.operation === "device_scope" && message.body.endpoint === this.device.id) this.scope = message.body.scope;
      this.messages.push(message);
    }
  }
  async wait(predicate: (m: any) => boolean): Promise<any> {
    const end = Date.now() + 20000;
    for (;;) { const found = this.messages.find(predicate); if (found) return found; if (Date.now() >= end) throw Error("app_result_timeout"); await this.fetch(); await Bun.sleep(25); }
  }
  async send(operation: string, body: unknown) {
    const request_id = c.hex(c.random(16)), envelope = await this.packet({ kind: "app_v3", operation, request_id, scope: this.scope, body, preview: null });
    this.socket.send({ type: "publish", envelope });
    const receipt = await this.socket.next();
    expect(receipt.type === "error" ? { type: receipt.type, code: receipt.code } : { type: receipt.type }).toEqual({ type: "stored" });
    return { request_id, envelope };
  }
  async request(operation: string, body: unknown) { const request = await this.send(operation, body); return this.wait(m => m.request_id === request.request_id); }
  async blob(method: "PUT" | "GET", manifest: p.MediaManifest, index: number, sealed?: Uint8Array) {
    const origin = this.url.replace(/^wss:/, "https:").replace(/\/e2e\/v1$/, "");
    const body = { v: 1, session: this.session, origin, binding: this.binding, endpoint: this.device.id, epoch: this.list.body.epoch, method, file_id: manifest.file_id, index, digest: sealed ? c.hex(await c.sha(sealed)) : "00".repeat(32), nonce: c.hex(c.random(32)), expires: Math.min(this.expires, Date.now() + 60000) };
    const proof = { body, signature: c.hex(await c.sign(this.signing, c.cat(p.domain("blob-auth"), c.C(body)))) };
    const response = await fetch(`${origin}/e2e/v1/blobs/${this.binding}/${manifest.file_id}/${index}`, { method, tls: { ca: this.cert }, headers: { authorization: `UnboundBlob ${Buffer.from(c.C(proof)).toString("base64url")}` }, ...(sealed ? { body: new Uint8Array(sealed) } : {}) });
    expect(response.ok).toBe(true); return new Uint8Array(await response.arrayBuffer());
  }
  async upload(bytes: Uint8Array, intent: any) {
    const manifest: p.MediaManifest = { v: 1, binding: this.binding, epoch: this.list.body.epoch, file_id: c.hex(c.random(16)), key: c.hex(c.random(32)), nonce_prefix: c.hex(c.random(8)), size: bytes.length, chunk_size: 65536, chunks: Math.max(1, Math.ceil(bytes.length / 65536)), sha256: c.hex(await c.sha(bytes)), filename: intent.filename, mime: intent.mime };
    const mediaActionId = c.hex(c.random(16));
    expect((await this.request("media_intent", { mediaActionId, intent: { ...intent, size: bytes.length, declaredSha256: manifest.sha256 }, manifest })).operation).toBe("media_result");
    this.socket.send({ type: "blob_reserve", file_id: manifest.file_id, chunks: manifest.chunks, recipients: [this.list.body.connector.id] });
    await this.fetch();
    for (let index = 0; index < manifest.chunks; index++) await this.blob("PUT", manifest, index, await p.mediaSeal(manifest, index, bytes.slice(index * 65536, (index + 1) * 65536)));
    expect((await this.request("media_status", { mediaActionId })).body.state).toBe("ready");
    return { mediaActionId, mediaId: manifest.file_id };
  }
  close() { this.socket?.close(); }
}
