// SPDX-License-Identifier: MIT
import { existsSync } from "node:fs";
import { join } from "node:path";
import { DeviceIdentity, readPrivate, writePrivate } from "./private-store";
import { check, hello, integer, object, OpenClawError, parseFrame, text, type GatewayEvent, type Hello, type OperationalCode, type OperationalLog } from "./protocol";
import { VERSION } from "../version";

export interface ClientOptions {
  url: string; dataDir: string;
  bootstrapToken?: string; password?: string;
  requestTimeoutMs?: number; reconnectMinMs?: number; reconnectMaxMs?: number;
  log?: OperationalLog;
  /** Fixed content-free instruction, suitable for CLI stderr; never approve. */
  operatorNotice?: (text: string) => void;
}
type Pending = { resolve: (value: unknown) => void; reject: (error: OpenClawError) => void; timer: ReturnType<typeof setTimeout>; connect: boolean; approvalResolve: boolean; chatSend: boolean };
function errorType(error: unknown) {
  return error instanceof OpenClawError ? "openclaw_error_type_gateway" : error instanceof Error ? "openclaw_error_type_native" : "openclaw_error_type_other";
}
export class OpenClawClient {
  readonly identity: DeviceIdentity;
  readonly scopes = ["operator.read", "operator.write", "operator.approvals"];
  private ws: WebSocket | undefined;
  private stopped = true;
  private token: string | undefined;
  private helloValue: Hello | undefined;
  private pairingRequestId: string | null = null;
  private reconnectTimer: ReturnType<typeof setTimeout> | undefined;
  private watchdog: ReturnType<typeof setTimeout> | undefined;
  private attempt = 0;
  private retryAfterMs = 0;
  private socketSeq: number | undefined;
  private readonly pending = new Map<string, Pending>();
  private readonly listeners = new Set<(event: GatewayEvent) => void>();
  private readonly readyListeners = new Set<(reconnect: boolean) => void>();
  private readonly waiters = new Set<{ resolve: (value: Hello) => void; reject: (error: OpenClawError) => void }>();
  private everConnected = false;
  constructor(readonly options: ClientOptions) {
    let url: URL;
    try { url = new URL(options.url); }
    catch (error) { throw new OpenClawError("openclaw_invalid_url"); }
    check(["ws:", "wss:"].includes(url.protocol) && !url.username && !url.password && !url.hash && !url.search, "openclaw_invalid_url");
    check(url.protocol === "wss:" || ["127.0.0.1", "[::1]"].includes(url.hostname), "openclaw_tls_required");
    check(!(options.bootstrapToken && options.password), "openclaw_ambiguous_auth");
    this.identity = new DeviceIdentity(options.dataDir);
    const path = this.credentialsPath;
    if (existsSync(path)) {
      const saved = readPrivate(path);
      check(object(saved) && saved.deviceId === this.identity.id && saved.url === options.url && saved.role === "operator" && Array.isArray(saved.scopes) && saved.scopes.every(text) && text(saved.token), "openclaw_invalid_credentials");
      this.token = saved.token;
    }
  }
  private get credentialsPath() { return join(this.options.dataDir, "openclaw-credentials.json"); }
  /** Private profile data is forwarded only through the authenticated stream. */
  get agentProfileState() {
    const max = this.helloValue?.policy.attachments?.maxBytes;
    return {
      connected: this.connected,
      approvalRequestId: this.pairingRequestId,
      engineVersion: this.helloValue?.server.version ?? null,
      maxUploadBytes: max === undefined ? null : max,
    };
  }
  get connected() { return this.helloValue !== undefined; }
  get policy() { check(this.helloValue, "openclaw_not_connected"); return this.helloValue.policy; }
  log(code: OperationalCode, count = 1) { this.options.log?.({ code, count }); }
  failure(code: OperationalCode, error: unknown) {
    this.log(code);
    this.log(errorType(error));
    const reason = error instanceof OpenClawError ? error.code : error instanceof Error ? error.message : "";
    // Only fixed local reasons may join an exported log. Remote messages and
    // native exceptions often contain user content or media bearer tickets.
    switch (reason) {
      case "openclaw_unsafe_artifact_url": case "openclaw_attachment_too_large": case "openclaw_invalid_artifact":
      case "openclaw_invalid_history_page": case "openclaw_invalid_run_ownership": case "openclaw_app_event_unrepresentable":
      case "openclaw_conversation_unrepresentable": case "openclaw_artifact_expired":
      case "openclaw_media_owner_required": case "openclaw_media_integrity": case "openclaw_approval_review_unavailable": this.log(reason); break;
      case "media_recipient_unavailable": this.log("openclaw_media_recipient_unavailable"); break;
      case "media_storage_overflow": this.log("openclaw_media_storage_overflow"); break;
    }
  }
  reportJournalFailure(code: "openclaw_compaction_failed" | "openclaw_delivery_failed", error: unknown) {
    try { this.failure(code, error); }
    catch (diagnosticError) {
      try { console.warn(code, "openclaw_diagnostic_write_failed", errorType(diagnosticError)); }
      catch { /* A broken stderr sink must also leave publication available. */ }
    }
  }
  onEvent(listener: (event: GatewayEvent) => void) { this.listeners.add(listener); return () => { this.listeners.delete(listener); }; }
  onReady(listener: (reconnect: boolean) => void) { this.readyListeners.add(listener); return () => { this.readyListeners.delete(listener); }; }
  start(): Promise<Hello> {
    if (this.helloValue) return Promise.resolve(this.helloValue);
    const result = new Promise<Hello>((resolve, reject) => this.waiters.add({ resolve, reject }));
    if (this.stopped) { this.stopped = false; this.open(); }
    return result;
  }
  private open() {
    if (this.stopped) return;
    this.socketSeq = undefined;
    const ws = new WebSocket(this.options.url); this.ws = ws;
    let challenged = false;
    this.armWatchdog(this.options.requestTimeoutMs ?? 30000, ws);
    ws.onmessage = event => {
      if (this.ws !== ws || this.stopped) return;
      try {
        check(typeof event.data === "string" && Buffer.byteLength(event.data) <= (this.helloValue?.policy.maxPayload ?? 8 * 1024 * 1024));
        const frame = parseFrame(event.data);
        this.armWatchdog(this.helloValue ? this.helloValue.policy.tickIntervalMs * 2 : this.options.requestTimeoutMs ?? 30000, ws);
        if (frame.type === "res") {
          const pending = this.pending.get(frame.id);
          if (!pending) return; // A timed-out response cannot settle a new RPC.
          this.pending.delete(frame.id); clearTimeout(pending.timer);
          if (frame.ok) pending.resolve(frame.payload);
          else {
            if (pending.approvalResolve) {
              // Never persist a remote error message or a user-controlled code.
              switch (frame.error?.code) {
                case "NOT_LINKED": this.log("openclaw_rpc_not_linked"); break;
                case "NOT_PAIRED": this.log("openclaw_rpc_not_paired"); break;
                case "AGENT_TIMEOUT": this.log("openclaw_rpc_agent_timeout"); break;
                case "INVALID_REQUEST": this.log("openclaw_rpc_invalid_request"); break;
                case "FORBIDDEN": this.log("openclaw_rpc_forbidden"); break;
                case "APPROVAL_NOT_FOUND": this.log("openclaw_rpc_approval_not_found"); break;
                case "UNAVAILABLE": this.log("openclaw_rpc_unavailable"); break;
                default: this.log("openclaw_rpc_other");
              }
            }
            if (pending.connect) this.pairingRequestId = null;
            // Opening the TCP port precedes Gateway readiness. Only retry a
            // connect explicitly marked transient; never replay an action RPC.
            if (pending.connect && frame.error?.code === "UNAVAILABLE" && frame.error.retryable === true && frame.error.details?.code !== "PAIRING_REQUIRED") {
              this.retryAfterMs = Math.min(frame.error.retryAfterMs ?? 0, 30000);
              pending.reject(new OpenClawError("openclaw_connection_unknown", "unknown"));
              return;
            }
            if (pending.connect && frame.error?.details?.code === "PAIRING_REQUIRED") {
              const requestId = frame.error.details.requestId;
              if (typeof requestId !== "string" || requestId.length < 1 || requestId.length > 128 || /[^0-9A-Za-z_-]/.test(requestId)) {
                this.log("openclaw_invalid_frame");
                pending.reject(new OpenClawError("openclaw_invalid_frame"));
                return;
              }
              this.pairingRequestId = requestId;
              this.log("openclaw_pairing_pending");
              this.options.operatorNotice?.("approve this device in OpenClaw: run openclaw devices list, then openclaw devices approve <requestId>");
            }
            // Only this pinned pre-admission refusal permits a send retry. The
            // remote text is matched here and never retained or exported.
            const placementChanged = pending.chatSend && frame.error?.code === "INVALID_REQUEST" &&
              /^(?:Error: )?Session [A-Za-z0-9._:-]{1,128} placement authority changed$/.test(frame.error.message);
            pending.reject(new OpenClawError(placementChanged ? "openclaw_placement_changed" : pending.connect && frame.error?.details?.code === "PAIRING_REQUIRED" ? "openclaw_pairing_pending" : "openclaw_rpc_rejected"));
          }
          return;
        }
        if (frame.event === "connect.challenge") {
          check(!challenged && !this.helloValue && object(frame.payload) && text(frame.payload.nonce) && integer(frame.payload.ts));
          challenged = true;
          void this.connect(ws, frame.payload.nonce, frame.payload.ts);
          return;
        }
        check(this.helloValue, "openclaw_invalid_frame");
        if (frame.seq !== undefined) {
          if (this.socketSeq !== undefined && frame.seq <= this.socketSeq) return;
          if (this.socketSeq !== undefined && frame.seq !== this.socketSeq + 1) this.deliver({ type: "event", event: "connector.gap", payload: {} });
          this.socketSeq = frame.seq;
        }
        this.deliver(frame);
      } catch (error) {
        const code = error instanceof OpenClawError ? error.code : "openclaw_invalid_frame";
        this.log(code === "openclaw_invalid_json" || code === "openclaw_unknown_frame" ? code : "openclaw_invalid_frame");
        ws.close(code === "openclaw_invalid_json" ? 1007 : 1008, "openclaw_invalid_frame");
      }
    };
    ws.onerror = () => { ws.close(); };
    ws.onclose = () => {
      if (this.ws !== ws) return;
      clearTimeout(this.watchdog); this.helloValue = undefined; this.ws = undefined;
      for (const pending of this.pending.values()) { clearTimeout(pending.timer); pending.reject(new OpenClawError("openclaw_connection_unknown", "unknown")); }
      this.pending.clear(); this.log("openclaw_disconnected");
      if (!this.stopped) {
        const minimum = this.options.reconnectMinMs ?? 1000, maximum = this.options.reconnectMaxMs ?? 30000;
        const delay = Math.max(this.retryAfterMs, Math.min(maximum, minimum * 2 ** Math.min(this.attempt++, 10)));
        this.retryAfterMs = 0;
        this.log("openclaw_reconnect"); this.reconnectTimer = setTimeout(() => this.open(), delay);
      }
    };
  }
  private deliver(event: GatewayEvent) {
    for (const listener of this.listeners) {
      try { listener(event); } catch (error) { this.log("openclaw_callback_failed"); }
    }
  }
  private armWatchdog(ms: number, ws: WebSocket) {
    clearTimeout(this.watchdog);
    this.watchdog = setTimeout(() => ws.close(1000, "openclaw_heartbeat_unknown"), ms);
  }
  private async connect(ws: WebSocket, nonce: string, signedAt: number) {
    const token = this.token ?? this.options.bootstrapToken?.trim() ?? "";
    const auth = this.token ? { deviceToken: this.token } : this.options.password ? { password: this.options.password.trim() } : token ? { token } : {};
    try {
      const value = hello(await this.requestInternal("connect", {
        minProtocol: 4, maxProtocol: 4,
        client: { id: "gateway-client", displayName: "Unbound Connector", version: VERSION, platform: process.platform, mode: "backend" },
        role: "operator", scopes: this.scopes, caps: ["tool-events", "exec-approvals"], auth,
        device: this.identity.proof(nonce, signedAt, this.scopes, token, process.platform),
      }, true));
      if (this.ws !== ws || this.stopped) return;
      check(this.scopes.every(scope => value.auth.scopes.includes(scope)), "openclaw_scope_denied");
      if (value.auth.deviceToken) this.saveToken(value.auth.deviceToken, value.auth.scopes);
      this.pairingRequestId = null;
      this.helloValue = value; this.attempt = 0; this.armWatchdog(value.policy.tickIntervalMs * 2, ws);
      this.log("openclaw_connected");
      for (const waiter of this.waiters) waiter.resolve(value); this.waiters.clear();
      for (const listener of this.readyListeners) {
        try { listener(this.everConnected); } catch (error) { this.log("openclaw_callback_failed"); }
      }
      this.everConnected = true;
    } catch (error) {
      if (!(error instanceof OpenClawError) || error.code !== "openclaw_pairing_pending" && error.outcome !== "unknown") {
        this.stopped = true;
        for (const waiter of this.waiters) waiter.reject(error instanceof OpenClawError ? error : new OpenClawError("openclaw_private_store_failed")); this.waiters.clear();
      }
      ws.close(1000, "openclaw_connect_pending");
    }
  }
  private saveToken(token: string, scopes: readonly string[]) {
    writePrivate(this.credentialsPath, { deviceId: this.identity.id, url: this.options.url, role: "operator", scopes, token }); this.token = token;
  }
  request(method: string, params: Record<string, unknown> = {}): Promise<unknown> {
    if (!this.connected) return Promise.reject(new OpenClawError("openclaw_not_connected"));
    return this.requestInternal(method, params, false);
  }
  private requestInternal(method: string, params: Record<string, unknown>, connect: boolean): Promise<unknown> {
    const ws = this.ws;
    if (!ws || ws.readyState !== WebSocket.OPEN) return Promise.reject(new OpenClawError("openclaw_not_connected"));
    const id = crypto.randomUUID(), frame = JSON.stringify({ type: "req", id, method, params });
    check(Buffer.byteLength(frame) <= (this.helloValue?.policy.maxPayload ?? 8 * 1024 * 1024), "openclaw_payload_too_large");
    check(ws.bufferedAmount + Buffer.byteLength(frame) <= (this.helloValue?.policy.maxBufferedBytes ?? 16 * 1024 * 1024), "openclaw_backpressure");
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => { this.pending.delete(id); this.log("openclaw_timeout_unknown"); reject(new OpenClawError("openclaw_timeout_unknown", "unknown")); }, this.options.requestTimeoutMs ?? 30000);
      this.pending.set(id, { resolve, reject, timer, connect, chatSend: method === "chat.send", approvalResolve: method === "exec.approval.resolve" || method === "approval.resolve" });
      try { ws.send(frame); }
      catch (error) { clearTimeout(timer); this.pending.delete(id); reject(new OpenClawError("openclaw_send_unknown", "unknown")); }
    });
  }
  async rotateToken() {
    const result = await this.request("device.token.rotate", { deviceId: this.identity.id, role: "operator", scopes: this.scopes });
    if (!object(result) || !text(result.token)) throw new OpenClawError("openclaw_rotation_unknown", "unknown");
    this.saveToken(result.token, this.scopes);
    this.ws?.close(1000, "openclaw_token_rotated");
  }
  async close() {
    this.stopped = true; clearTimeout(this.reconnectTimer); clearTimeout(this.watchdog);
    const error = new OpenClawError("openclaw_closed_unknown", "unknown");
    for (const waiter of this.waiters) waiter.reject(error); this.waiters.clear();
    for (const p of this.pending.values()) { clearTimeout(p.timer); p.reject(error); } this.pending.clear();
    this.helloValue = undefined;
    const ws = this.ws; this.ws = undefined;
    // Bun does not guarantee a close event when a CONNECTING socket is
    // terminated. Stale socket callbacks are fenced by this.ws.
    if (ws?.readyState === WebSocket.CONNECTING) ws.terminate();
    else if (ws && ws.readyState !== WebSocket.CLOSED) await new Promise<void>(resolve => {
      const timer = setTimeout(() => { this.log("openclaw_timeout_unknown"); ws.terminate(); resolve(); }, 500);
      ws.addEventListener("close", () => { clearTimeout(timer); resolve(); }, { once: true });
      if (ws.readyState === WebSocket.OPEN) ws.close(1000, "openclaw_closed");
    });
  }
}
