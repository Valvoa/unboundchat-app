// SPDX-License-Identifier: MIT
import { rebind } from "../support/ports";
import { createHash, createPublicKey, randomBytes, verify } from "node:crypto";
import type { Server, ServerWebSocket } from "bun";
type SocketData = { nonce: string; ts: number; authenticated: boolean };

/** Loopback fixture using the pinned 2026.10.5 reply shapes. It uses
 * its own signature builder so a client signing bug cannot bless itself. */
export class FakeGateway {
  paired = true;
  pairingRequestId: unknown = "fixture-pair";
  startingConnections = 0;
  token = "fixture-device-token";
  readonly bootstrap = "fixture-bootstrap-token";
  connections = 0;
  signatures = 0;
  readonly requests: { method: string; params: any }[] = [];
  readonly sockets = new Set<ServerWebSocket<{ nonce: string; ts: number; authenticated: boolean }>>();
  readonly sessions: any[] = [{ key: "agent:main:main", agentId: "main", sessionId: "generation-1", label: "Main" }];
  readonly history = new Map<string, any[]>();
  /** Optional delta cursor per session. With a cursor set, the fixture still
   * returns the whole history: the adapter's cursor commit is what tests read. */
  readonly deltaCursors = new Map<string, string>();
  readonly approvals: any[] = [];
  readonly ignored = new Set<string>();
  readonly replies = new Map<string, unknown>();
  readonly rejections = new Map<string, { code: string; retryable: boolean; message?: string }>();
  readonly rejectionsOnce = new Map<string, { code: string; retryable: boolean; message?: string }>();
  attachmentPolicy: Record<string, unknown> | undefined;
  server: Server<SocketData>;
  constructor() { this.server = this.listen(0); }
  private listen(port: number) {
    return Bun.serve<SocketData>({
      hostname: "127.0.0.1", port,
      fetch: (request, server) => {
        if (server.upgrade(request, { data: { nonce: randomBytes(16).toString("hex"), ts: Date.now(), authenticated: false } })) return;
        return new Response(null, { status: 400 });
      },
      websocket: {
        open: ws => {
          this.connections++;
          this.sockets.add(ws);
          ws.send(JSON.stringify({ type: "event", event: "connect.challenge", payload: { nonce: ws.data.nonce, ts: ws.data.ts } }));
        },
        close: ws => { this.sockets.delete(ws); },
        message: (ws, raw) => {
          const frame = JSON.parse(String(raw));
          const { method, params } = frame;
          this.requests.push({ method, params });
          const reply = (payload: unknown) => ws.send(JSON.stringify({ type: "res", id: frame.id, ok: true, payload }));
          if (this.ignored.has(method)) return;
          if (method === "connect") {
            if (this.startingConnections > 0) {
              this.startingConnections--;
              ws.send(JSON.stringify({ type: "res", id: frame.id, ok: false, error: { code: "UNAVAILABLE", message: "fixture", retryable: true, retryAfterMs: 1, details: { reason: "gateway_starting" } } }));
              return;
            }
            const d = params.device;
            const pub = Buffer.from(d.publicKey, "base64url");
            const normalize = (value: string = "") => value.trim().replace(/[A-Z]/g, c => c.toLowerCase());
            const credential = params.auth.deviceToken ?? params.auth.token ?? "";
            const signed = ["v3", d.id, params.client.id, params.client.mode, params.role, params.scopes.join(","), String(d.signedAt), credential.trim(), d.nonce, normalize(params.client.platform), normalize(params.client.deviceFamily)].join("|");
            const key = createPublicKey({ key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), pub]), type: "spki", format: "der" });
            const valid = params.minProtocol === 4 && params.maxProtocol === 4 && params.role === "operator" && params.client.mode === "backend" && params.client.id === "gateway-client" &&
              d.nonce === ws.data.nonce && d.signedAt === ws.data.ts && createHash("sha256").update(pub).digest("hex") === d.id && verify(null, Buffer.from(signed), key, Buffer.from(d.signature, "base64url"));
            if (!valid) {
              ws.send(JSON.stringify({ type: "res", id: frame.id, ok: false, error: { code: "INVALID_REQUEST", message: "fixture", details: { code: "DEVICE_AUTH_SIGNATURE_INVALID" } } }));
              return;
            }
            this.signatures++;
            if (!this.paired) {
              ws.send(JSON.stringify({ type: "res", id: frame.id, ok: false, error: { code: "UNAVAILABLE", message: "fixture", details: { code: "PAIRING_REQUIRED", requestId: this.pairingRequestId } } }));
              return;
            }
            ws.data.authenticated = true;
            reply({ type: "hello-ok", protocol: 4, server: { version: "2026.10.5", connId: String(this.connections) }, features: { methods: [], events: [] }, snapshot: {}, auth: { role: "operator", scopes: params.scopes, deviceToken: this.token }, policy: { maxPayload: 8 * 1024 * 1024, maxBufferedBytes: 16 * 1024 * 1024, tickIntervalMs: 30000, ...(this.attachmentPolicy ? { attachments: this.attachmentPolicy } : {}) } });
            return;
          }
          if (!ws.data.authenticated) throw new Error("fixture_request_before_auth");
          if (this.rejectionsOnce.has(method)) { const error = this.rejectionsOnce.get(method)!; this.rejectionsOnce.delete(method); ws.send(JSON.stringify({ type: "res", id: frame.id, ok: false, error: { message: "fixture", ...error } })); return; }
          if (this.rejections.has(method)) { ws.send(JSON.stringify({ type: "res", id: frame.id, ok: false, error: { message: "fixture", ...this.rejections.get(method) } })); return; }
          if (this.replies.has(method)) { reply(this.replies.get(method)); return; }
          if (method === "sessions.list") reply({ sessions: this.sessions.slice(params.offset ?? 0, (params.offset ?? 0) + (params.limit ?? 100)), total: this.sessions.length });
          else if (method === "sessions.subscribe") reply({ subscribed: true, list: { sessions: this.sessions } });
          else if (method === "sessions.messages.subscribe") reply({ subscribed: true });
          else if (method === "exec.approval.list") reply(this.approvals);
          else if (method === "chat.history") {
            const all = this.history.get(params.sessionKey) ?? [], offset = params.offset ?? 0, limit = params.limit ?? 100;
            const tail = this.deltaCursors.get(params.sessionKey);
            reply({ sessionKey: params.sessionKey, sessionId: "generation-1", messages: all.slice(offset, offset + limit), hasMore: offset + limit < all.length, nextOffset: offset + limit < all.length ? offset + limit : null, ...(tail ? { deltaCursor: tail } : {}) });
          }
          else if (method === "sessions.create") {
            const session = { key: `agent:main:${this.sessions.length}`, agentId: "main", sessionId: `generation-${this.sessions.length}`, label: params.label ?? null };
            this.sessions.push(session); reply({ ok: true, key: session.key, sessionId: session.sessionId, entry: session, resolved: {} });
          }
          else if (method === "exec.approval.resolve") reply({ ok: true });
          else if (method === "chat.abort") reply({ ok: true, aborted: false, runIds: [] });
          else if (method === "chat.send") reply({ runId: `run-${params.idempotencyKey}`, status: "started" });
          else if (method === "device.token.rotate") { this.token = "rotated-fixture-token"; reply({ token: this.token }); }
          else if (method === "artifacts.download") reply({ artifact: { id: params.artifactId }, encoding: "base64", data: Buffer.from("fixture-media").toString("base64") });
          else reply({ applied: true });
        },
      },
    });
  }
  get url() { return `ws://127.0.0.1:${this.server.port}`; }
  event(event: string, payload: unknown, seq?: number) {
    for (const ws of this.sockets) if (ws.data.authenticated) ws.send(JSON.stringify({ type: "event", event, payload, ...(seq === undefined ? {} : { seq }) }));
  }
  chat(sessionKey: string, runId: string, state: string, seq: number, extra: Record<string, unknown> = {}) {
    this.event("chat", { sessionKey, runId, state, seq, ...extra });
  }
  raw(value: string) { for (const ws of this.sockets) ws.send(value); }
  async drop() {
    const port = this.server.port!;
    await this.server.stop(true);
    this.server = await rebind(() => this.listen(port));
  }
  async close() { await this.server.stop(true); }
}
