// SPDX-License-Identifier: MIT
import { MailboxAccountAuthority, type VerifiedAccountProof } from "./account-authority";
import { AddAutoControl, type AutoLease } from "./add-auto-control";
import { groupedPair, hasGroups } from "./add-auto-capacity";
import { AddAutoBinding, autoObserved, type AutoReadJob } from "./add-auto-binding";
import { autoEnabled, MODE, same } from "./add-auto-wire";
import { addCodeEnabled, addCodeObjectName, addressFreeCleanup } from "./add-code";
import { AddCodeReadMailbox, addCodeReadMember } from "./add-code-read";
import { AddCodeQuotaError, addressRecord, requireAddCodeQuota, type AddressIds } from "./add-code-quota";
import { DeviceAddressReconnect, deviceAddressKeys, preparedDeviceAddress, requestDeviceAddress, savedDeviceAddress, type DeviceAddress, type DeviceAddressKeys } from "./add-code-address";
import { PairingMailbox, type PairFrame } from "./pairing";
import type { VerifiedBootAdmission } from "./guest-admission";
import type { DevicePrincipal } from "./boot-grants";
import { BootPairingMailbox } from "./boot-pairing";
import { authRequire, authRejectionReason } from "./auth-error";
import { LivePeerOfflineError, VolatileLiveLane } from "./live";
import type { PushDeliveryResult } from "../push";
import { operationDeploymentMode } from "../operation-control";
import { verifyAccountRequest } from "../auth";
import { DeviceKeyAuthProvider, SupabaseAuthProvider, PENDING_AUTH_BINDING_LIMIT, PENDING_AUTH_ENDPOINT_LIMIT, type Session } from "./auth";
import { endpointKey, registry } from "./auth";
import { CloudBindingPlan, CloudPlanError, cloudErrorStatuses, cloudLog } from "../grants/cloud-plan";
import { readRelayGrant, proveRelayGrant, requestRelayGrant, type RelayGrantProof } from "../grants/relay-grant";
import { encode64 } from "../grants/service-grant";
import type { ServiceGrant } from "../grants/service-grant";
import { CloudBudget } from "../grants/cloud-budget";
import { Mailbox, PublishStreamConflict, type WakeJob } from "./mailbox";
import { MemoryMailboxStorage, type MailboxStorage } from "./storage";
import { C, digest, MailboxError, boundedBody, canonical, decode, exact, randomHex, requireThat, utf8, type AuthChallenge, type AuthFrame, type BlobProof, type Device, type Envelope, hexField, uint, gateway, verify } from "./wire";
interface Attachment { autoNoticeAfter?: string; autoNoticeDone?: boolean; autoLease?: AutoLease; autoRequest?: string; autoReady?: boolean; autoWork?: string; autoWakePending?: boolean; autoRpc?: string; codeNoticeReady?: boolean; codeWork?: string; ip?: AddressIds; ipUnavailable?: true; role: "mailbox"; connection: string; origin: string; challenge: AuthChallenge; pair?: { binding: string; endpoint: string; id: string }; session: string | null; publishRefusal?: "offered" | 1; live?: boolean; wake?: boolean; deletionSession?: Session }
const MAILBOX_SOCKET_LIMIT = 64;
const BOOTSTRAP_SOCKET_LIMIT = 16;
const PAIR_SOCKET_LIMIT = 2;
/** Public proof receipt only; no signed list, content, encryption keys or targets. */
export interface MailboxDeletionReceipt {
  binding: string; endpoint: string; signKey: string; epoch: number; listHash: string; requestHash: string;
}
export interface MailboxHost {
  deletionReceipt?(): MailboxDeletionReceipt | undefined;
  deleteMailbox?(receipt: MailboxDeletionReceipt): Promise<void>;
  plan?: CloudBindingPlan;
  budget?(): CloudBudget;
  configureAlerts?(binding: string, device: import("../server-alerts").AlertDevice, mutedUntil: number): Promise<void>;
  admitBootBinding?(binding: string, account: string | undefined, serviceGrant: ServiceGrant | null, principal?: DevicePrincipal): Promise<void>;
  retireBootBinding?(): Promise<void>;
  accept(socket: WebSocket): void;
  sockets(): WebSocket[];
  alarm(at: number | null): Promise<void>;
  sendWake(job: WakeJob): Promise<boolean | PushDeliveryResult>;
}
export class MailboxTransport {
  readonly box: Mailbox;
  private readonly authority: MailboxAccountAuthority;
  private readonly live = new VolatileLiveLane();
  private readonly retiredReadSockets = new WeakSet<WebSocket>();
  private readonly autoHttp = new Set<{ id: string; deadline: number; finish: (result: unknown) => void }>();
  constructor(private readonly store: MailboxStorage, private readonly host: MailboxHost, private readonly env: Env,
    options: { strictAccountAdmission?: boolean } = {}) {
    this.authority = new MailboxAccountAuthority(store, env, options.strictAccountAdmission);
    this.authority.retainHistoricalAdmissions();
    this.box = new Mailbox(store, Date.now, host.plan, host.budget, {}, this.authority);
    for (const socket of host.sockets()) this.retireLegacyReadSocket(socket);
  }
  agentSocket(socket: WebSocket): boolean {
    const attachment = socket.deserializeAttachment() as Attachment;
    if (!attachment?.session || attachment.live) return false;
    try { return this.box.session(attachment.session).endpoint === this.box.currentList()?.body.connector.id; }
    catch (error) {
      console.log(JSON.stringify({ code: "server_alert.degraded", errorType: "MailboxError", errorCode: "alert_session_expired" }));
      return false;
    }
  }
  agentConnected(exclude?: WebSocket): boolean {
    const connector = this.box.currentList()?.body.connector.id;
    if (!connector) return false;
    return this.host.sockets().some(socket => {
      if (socket === exclude || socket.readyState !== WebSocket.OPEN) return false;
      const attachment = socket.deserializeAttachment() as Attachment;
      if (!attachment?.session || attachment.live) return false;
      try { return this.box.session(attachment.session).endpoint === connector; }
      catch (error) {
        console.log(JSON.stringify({ code: "server_alert.degraded", errorType: "MailboxError", errorCode: "alert_session_expired" }));
        return false;
      }
    });
  }
  async fetch(request: Request, verified?: VerifiedBootAdmission): Promise<Response> {
    try {
      requireThat(operationDeploymentMode(this.env) === "serving", "temporarily_unavailable", 503);
      const url = new URL(request.url);
      requireThat(url.protocol === "https:", "forbidden", 403);
      if (url.pathname.startsWith("/e2e/v7/add-auto/")) return await this.autoReadFetch(request, url);
      if (url.pathname.startsWith("/e2e/v6/add-code/")) return await this.readFetch(request, url);
      if (url.pathname === "/e2e/v1" && request.method === "POST") {
        requireThat([...url.searchParams.keys()].join(",") === "binding", "invalid_shape");
        const value = decode(await boundedBody(request, 160000));
        exact(value, ["extension", "operation", "body"]);
        if (value.operation === "reserve" || value.operation === "grant") { const body = value.body; requireThat(body && typeof body === "object" && "setup" in body && body.setup && typeof body.setup === "object" && "binding" in body.setup && body.setup.binding === url.searchParams.get("binding"), "invalid_shape"); }
        const operation = ["grant", "reserve", "server", "announce", "reject", "poll", "challenge", "select", "result", "cancel"].includes(String(value.operation)) ? String(value.operation) : "unsupported";
        const started = Date.now();
        const serviceGrant = await requestRelayGrant(request, this.env);
        console.log(JSON.stringify({ code: "boot_pairing_mailbox_started", operation }));
        const result = await new BootPairingMailbox(this.store, Date.now, this.authority, () => this.schedule()).request(value, url.origin, async (scope, grant, setup) => {
          if (verified) {
            requireThat(verified.admission.principal?.key === verified.principal.key && scope.principal?.key === verified.principal.key, "unauthenticated", 401);
            if (grant !== undefined) {
              requireThat(this.host.admitBootBinding, "unauthenticated", 401);
              await this.host.admitBootBinding(scope.binding, undefined, null, verified.principal);
            }
            return { ...verified.admission, ...(grant === undefined ? {} : { commit: async () => {
              const issuer = this.env.ABUSE_GUARD.getByName(`boot-device:${verified.principal.key}`);
              const committed = await issuer.consumeBootGrant({ ...scope, principal: verified.principal }, grant);
              if (!committed.ok) throw new MailboxError(committed.code, committed.status);
            } }) };
          }
          const auth = await verifyAccountRequest(request, this.env);
          if (!auth.ok && !serviceGrant) {
            if (auth.status === 503) throw new MailboxError("temporarily_unavailable", 503);
            return null;
          }
          const account = auth.ok ? auth.account.accountId : serviceGrant!.member_id;
          const capture = auth.ok && !this.authority.skipCapture("boot");
          const sessionId = auth.ok && capture ? auth.account.sessionId : undefined;
          requireThat(!capture || sessionId, "account_proof_required", 401);
          const serviceAdmitted = !auth.ok;
          const proof = sessionId ? { accountId: account, sessionId } : undefined;
          const pending = this.store.get<{ proof?: VerifiedAccountProof }>("boot:grant");
          const matchesSource = !!pending?.proof && canonical(pending.proof) === canonical(proof ?? null);
          if (this.authority.enforcing && pending?.proof) requireThat(matchesSource, "unauthenticated", 401);
          const issuer = this.env.ABUSE_GUARD.getByName(`boot-account:${account}`);
          if (grant === undefined) {
            const issued = await issuer.mintBootGrant({ ...scope, account });
            if (!issued.ok) throw new MailboxError(issued.code, issued.status);
            return { account, proof, candidateHash: "", grant: issued.grant, candidate_token: issued.candidate_token };
          }
          // Validate the capability without charging a live slot before pins.
          const consumed = await issuer.consumeBootGrant({ ...scope, account, check_only: true }, grant);
          if (!consumed.ok) throw new MailboxError(consumed.code, consumed.status);
          const oldRoute = this.store.get<{ serviceAdmitted?: boolean }>("boot:route");
          if (proof && matchesSource && (!oldRoute || oldRoute.serviceAdmitted === false)) {
            await this.authority.pinBoot(scope.binding, scope.setup_hash, setup.owner_key, setup.device, proof);
          }
          requireThat(this.host.admitBootBinding, "unauthenticated", 401);
          await this.host.admitBootBinding(scope.binding, account, serviceGrant);
          return { account, serviceAdmitted, candidateHash: consumed.candidateHash, commit: async () => {
            const committed = await issuer.consumeBootGrant({ ...scope, account }, grant);
            if (!committed.ok) throw new MailboxError(committed.code, committed.status);
          } };
        }, verified?.principal);
        if (operation === "cancel") await this.host.retireBootBinding?.();
        if (operation !== "poll") await this.schedule();
        console.log(JSON.stringify({ code: "boot_pairing_mailbox_ok", operation, elapsedMs: Date.now() - started }));
        return Response.json(result, { headers: { "cache-control": "no-store" } });
      }
      if (url.pathname === "/e2e/v1") {
        requireThat(request.method === "GET", "invalid_shape");
        const pairId = url.searchParams.get("pair_id");
        requireThat([...url.searchParams.keys()].length === (pairId ? 3 : 2) && url.searchParams.getAll("binding").length === 1 && url.searchParams.getAll("endpoint").length === 1 && (!pairId || url.searchParams.getAll("pair_id").length === 1));
        const binding = url.searchParams.get("binding")!, endpoint = url.searchParams.get("endpoint")!;
        // Preserve the exact deletion receipt retry for its initiating device.
        // Native WebSocket adapters preserve HTTP 410 on a refused upgrade.
        if (this.store.get("deleted") && (pairId || this.host.deletionReceipt?.()?.endpoint !== endpoint)) {
          cloudLog("mailbox", "blocked", { errorType: "MailboxError", errorCode: "mailbox_deleted" });
          return Response.json({ error: "mailbox_deleted" }, { status: 410, headers: { "cache-control": "no-store" } });
        }
        requireThat(request.headers.get("upgrade")?.toLowerCase() === "websocket", "invalid_shape");
        if (pairId) {
          gateway(binding); hexField(endpoint, 16);
          const bootstrap = new PairingMailbox(this.store);
          bootstrap.admit(pairId, binding, endpoint);
          await this.requirePairAdmin(bootstrap, pairId, binding);
          bootstrap.admit(pairId, binding, endpoint);
          const sockets = this.host.sockets().filter(s => !this.retireLegacyReadSocket(s) && s.readyState === WebSocket.OPEN);
          requireAddCodeQuota(sockets.length < MAILBOX_SOCKET_LIMIT, "mailbox_socket_capacity");
          // Attachments survive hibernation. Count all bootstrap endpoints together
          // so one invitation cannot spend the capacity reserved for member auth.
          const pairs = sockets.map(socket => (socket.deserializeAttachment() as Attachment)?.pair).filter(pair => pair !== undefined);
          const reason = pairs.length >= BOOTSTRAP_SOCKET_LIMIT ? "bootstrap_socket_limit" :
            pairs.filter(pair => pair.binding === binding && pair.id === pairId).length >= PAIR_SOCKET_LIMIT ? "pair_socket_limit" : null;
          if (reason) {
            cloudLog("mailbox_pair_socket", "blocked", { errorType: "MailboxError", errorCode: "quota_exceeded", reason });
            throw new MailboxError("quota_exceeded", 429);
          }
          const pair = new WebSocketPair(), client = pair[0], server = pair[1];
          this.host.accept(server);
          server.serializeAttachment({ role: "mailbox", connection: randomHex(16), origin: url.origin, session: null, pair: { binding, endpoint, id: pairId } });
          for (const frame of bootstrap.pending(pairId, binding, endpoint)) server.send(canonical(frame));
          const route = bootstrap.route(pairId, binding), recipient = endpoint === route.admin.id ? route.admin : route.deviceIdentity;
          if (recipient) this.replayAutoNotices(server, recipient, pairId);
          return new Response(null, { status: 101, webSocket: client });
        }
        // Only keyed names are saved. Chat still opens without a usable abuse
        // key; such a socket is marked, not given the missing-address bucket.
        const ip = (addCodeEnabled(this.env) || autoEnabled(this.env)) ? await Promise.resolve().then(() => requestDeviceAddress(deviceAddressKeys(this.env), request.headers.get("cf-connecting-ip"))).then(a => a.ip, () => null) : undefined;
        const provider = new DeviceKeyAuthProvider(this.authStore()), challenge = await provider.challenge(url.origin, binding, endpoint);
        // Re-read attachments after every await; they survive hibernation and
        // are the authority for pending sockets, including consumed proofs.
        this.reservePendingSocket(binding, endpoint);
        const pair = new WebSocketPair(), client = pair[0], server = pair[1];
        this.host.accept(server);
        const attachment: Attachment = { role: "mailbox", connection: randomHex(16), origin: url.origin, ...ip ? { ip: addressRecord(ip) } : ip === null ? { ipUnavailable: true } : {}, challenge, session: null };
        if (request.headers.get("Unbound-Publish-Refusal") === "1") attachment.publishRefusal = "offered";
        server.serializeAttachment(attachment);
        const accountProof = request.headers.get("Unbound-Account-Proof") === "1" &&
          !this.store.get("deleted") && this.authority.supportsBearer(registry(this.store));
        server.send(canonical({ type: "challenge", body: challenge, ...(accountProof ? { account_proof: 1 } : {}) }));
        await this.schedule();
        return new Response(null, { status: 101, webSocket: client });
      }
      const match = /^\/e2e\/v1\/blobs\/(gw-[A-Za-z0-9_-]{1,80})\/([0-9a-f]{32})\/(0|[1-9][0-9]{0,3})$/.exec(url.pathname);
      requireThat(match && url.search === "" && (request.method === "PUT" || request.method === "GET"), "forbidden", 403);
      const authorization = request.headers.get("authorization");
      requireThat(authorization && authorization.length <= 4096 && /^UnboundBlob [A-Za-z0-9_-]+$/.test(authorization), "unauthenticated", 401);
      const encoded = authorization.slice(12), bytes = Uint8Array.from(atob(encoded.replace(/-/g, "+").replace(/_/g, "/")), c => c.charCodeAt(0));
      requireThat(btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "") === encoded, "invalid_encoding");
      const proof = decode(bytes, 3072) as BlobProof;
      requireThat(!request.headers.has("range"), "invalid_shape");
      if (request.method === "GET") requireThat(request.body === null, "invalid_shape");
      const body = request.method === "PUT" ? await boundedBody(request, 65552) : undefined;
      if (request.method === "PUT") {
        const session = this.box.session(proof.body.session);
        const key = endpointKey(registry(this.store), session.endpoint, Date.now());
        const grant = await requestRelayGrant(request, this.env);
        const deviceKey = encode64(Uint8Array.from(key.match(/../g)!, pair => parseInt(pair, 16)));
        await this.box.plan.admit(grant?.device_key === deviceKey ? grant : null, async () => {
          await this.host.budget?.().reserve(0);
        });
      }
      const readOrWrite = () => this.box.blob(proof, request.method, url.origin, match[1]!, match[2]!, Number(match[3]), body);
      const result = request.method === "PUT" ? await this.cloudWrite(0, readOrWrite) : await readOrWrite();
      await this.schedule();
      return new Response(result, { status: result ? 200 : 201, headers: { "cache-control": "no-store", "content-type": "application/octet-stream", "x-content-type-options": "nosniff" } });
    } catch (error) {
      const boot = request.method === "POST" && new URL(request.url).pathname === "/e2e/v1";
      // An infrastructure failure may follow a committed boot write. Preserve
      // exact retries instead of blaming the client's envelope or discarding it.
      const unexpectedBoot = boot && !(error instanceof MailboxError) && !(error instanceof CloudPlanError);
      const errorCode = unexpectedBoot ? "temporarily_unavailable" : code(error);
      if (boot) console.log(JSON.stringify({ code: "boot_pairing_mailbox_failed", errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode }));
      const auth = request.method === "GET" && new URL(request.url).pathname === "/e2e/v1";
      if (auth) this.rejectAuth(error, "challenge");
      cloudLog("mailbox", "failed", { errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode });
      return Response.json({ error: errorCode }, { status: error instanceof CloudPlanError ? cloudErrorStatuses[error.code] : error instanceof MailboxError ? error.status : unexpectedBoot ? 503 : 400, headers: { "cache-control": "no-store" } }); }
  }
  async message(socket: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if (this.retireLegacyReadSocket(socket)) return;
    let authenticating = true;
    let requestId: string | undefined;
    let rpcResult = "add_code_rpc_result";
    let replied = false;
    let disabledFrame = false;
    let checkingReplayConnector = false;
    const respond = (value: unknown) => {
      if (replied) return;
      const wire = canonical(value);
      replied = true;
      socket.send(wire);
    };
    try {
      const attachment = socket.deserializeAttachment() as Attachment;
      authenticating = !attachment?.session;
      requireThat(operationDeploymentMode(this.env) === "serving", "temporarily_unavailable", 503);
      requireThat(attachment?.role === "mailbox", "unauthenticated", 401);
      requireThat(typeof message === "string", "invalid_encoding");
      const value = decode(utf8(message)); exact(value, Object.keys(value as object));
      if (value.type === "add_code_rpc" || value.type === "add_auto_rpc") { hexField(value.request_id, 16); requestId = value.request_id; rpcResult = value.type === "add_auto_rpc" ? "add_auto_rpc_result" : "add_code_rpc_result"; }
      if (attachment.deletionSession && this.store.get("deleted")) {
        requireThat(value.type === "binding_delete", "forbidden", 403);
        await this.deleteBinding(socket, value, attachment.deletionSession, respond);
        return;
      }
      if (value && typeof value === "object" && "type" in value && typeof value.type === "string" && (value.type.startsWith("add_code_") || value.type === "add_terminal_fetch") && !addCodeEnabled(this.env) && !this.r6Recovery(value, attachment)) {
        disabledFrame = true;
        console.log(JSON.stringify({ code: "add_code.mode.observed", enabled: false }));
        const response = { type: "error", code: "not_found" };
        respond(requestId ? { type: "add_code_rpc_result", request_id: requestId, response } : response); return;
      }
      if (attachment.pair) {
        authenticating = false;
        const route = attachment.pair;
        requireThat(value.type === "pair" && value.pair_id === route.id, "forbidden", 403);
        const list = this.box.currentList(); requireThat(list, "forbidden", 403);
        const bootstrap = new PairingMailbox(this.store);
        await this.requirePairAdmin(bootstrap, route.id, route.binding);
        const frame = await this.cloudWrite(C(value).length, () => bootstrap.publish(value, route.binding, route.endpoint, list, false, () => {
          if (this.store.get(`adc7-bind:pair-gate:${route.id}`)) requireThat(autoEnabled(this.env) && addCodeEnabled(this.env), "not_found", 404);
        }));
        this.forwardPair(frame);
        await this.maintainAlarmAfterMessage();
        return;
      }
      if (value.type === "wake_subscribe" && !attachment.session) {
        authenticating = false;
        throw new MailboxError("forbidden", 403);
      }
      if (!attachment.session) {
        authRequire(C(value).length <= 40960 && canonical(value.challenge) === canonical(attachment.challenge), "challenge_mismatch");
        const frame = value as unknown as AuthFrame;
        const provider = frame.provider === "supabase" ? new SupabaseAuthProvider(this.store, async (token, _binding, accountId) => {
          const result = await verifyAccountRequest(new Request("https://mailbox.invalid", { headers: { authorization: `Bearer ${token}` } }), this.env);
          if (!result.ok && result.status === 503) throw new MailboxError("temporarily_unavailable", 503);
          if (!result.ok) return false;
          if (this.authority.skipCapture("connect")) return result.account.accountId === accountId;
          requireThat(result.account.sessionId, "account_proof_required", 401);
          return { accountId: result.account.accountId, sessionId: result.account.sessionId };
        }) : new DeviceKeyAuthProvider(this.authStore(attachment.challenge));
        const deleted = !!this.store.get("deleted");
        const session = deleted ? await this.authenticateDeletion(frame, attachment, provider) :
          await this.box.authenticate(frame, attachment.connection, attachment.origin, provider);
        if (socket.readyState !== WebSocket.OPEN || deleted !== !!this.store.get("deleted")) {
          if (!deleted) this.box.close(session.id);
          throw new MailboxError("unauthenticated", 401);
        }
        if (!deleted && session.endpoint === this.box.currentList()?.body.connector.id) {
          try {
            await this.requireLiveSession(session);
            requireThat(socket.readyState === WebSocket.OPEN && !this.store.get("deleted"), "unauthenticated", 401);
          } catch (error) {
            this.box.close(session.id);
            throw error;
          }
        }
        attachment.session = session.id;
        if (deleted) attachment.deletionSession = session;
        const publishRefusal = attachment.publishRefusal === "offered" && session.epoch > 0 && !attachment.deletionSession;
        if (publishRefusal) attachment.publishRefusal = 1;
        else delete attachment.publishRefusal;
        socket.serializeAttachment(attachment);
        respond({ type: "authenticated", session: session.id, expires: session.expires, ...(publishRefusal ? { publish_refusal: 1 } : {}) });
        authenticating = false;
        if (!this.store.get("deleted") && session.endpoint === this.box.currentList()?.body.connector.id) {
          const connector = this.box.currentList()!.body.connector, pair = new PairingMailbox(this.store);
          for (const frame of pair.pendingConnector(session.binding, session.endpoint)) {
            if (frame.envelope.header.recipients[0]!.key_id !== connector.key_id) {
              cloudLog("mailbox_pair", "blocked", { errorType: "MailboxError", errorCode: "pair_recipient_key_changed" });
              continue;
            }
            checkingReplayConnector = true;
            await this.requireLiveSession(session);
            checkingReplayConnector = false;
            try {
              const route = pair.route(frame.pair_id, session.binding);
              const current = registry(this.store);
              await this.authority.requireReplayAdmin(current, connector, route.admin);
              const latest = pair.route(frame.pair_id, session.binding);
              this.box.session(session.id);
              requireThat(registry(this.store).hash === current.hash &&
                canonical(latest.admin) === canonical(route.admin) && latest.connector.id === connector.id &&
                latest.packets.some(packet => canonical(packet) === canonical(frame)), "stale_epoch");
              requireThat(socket.readyState === WebSocket.OPEN &&
                (socket.deserializeAttachment() as Attachment).session === session.id, "unauthenticated", 401);
              socket.send(canonical(frame));
            } catch (error) {
              cloudLog("mailbox_pair", "blocked", { errorType: "MailboxError", errorCode: code(error) });
            }
          }
        }
      } else {
        let session: Session;
        try {
          session = this.box.session(attachment.session, false);
          requireThat(session.connection === attachment.connection && session.origin === attachment.origin, "unauthenticated", 401);
        } catch (error) {
          if (value.type === "wake_subscribe") throw new MailboxError("forbidden", 403);
          throw error;
        }
        await this.requireLiveSession(session);
        if (!attachment.live && !this.store.get("deleted")) this.box.phoneActivity(session);
        await this.frame(socket, value, session, respond);
      }
      await this.maintainAlarmAfterMessage();
    } catch (error) {
      cloudLog("mailbox", "failed", { errorType: "MailboxError", errorCode: code(error) });
      if (disabledFrame) return;
      if (authenticating) {
        if (!replied) {
          const reason = this.rejectAuth(error, "proof");
          this.close(socket); socket.close(4401, reason);
        }
        return;
      }
      const attachment = socket.deserializeAttachment() as Attachment;
      if (!replied) {
        const response = error instanceof PublishStreamConflict && attachment?.publishRefusal === 1 && !attachment.live && !attachment.deletionSession
          ? { type: "publish_refused", code: error.code, id: error.id, hash: error.hash }
          : { type: "error", code: code(error) };
        respond(requestId ? { type: rpcResult, request_id: requestId, response } : response);
      }
      if (attachment?.autoLease?.mode === "creation" && (!autoEnabled(this.env) || !addCodeEnabled(this.env))) { this.close(socket); socket.close(4400, "not_found"); }
      else if (error instanceof MailboxError && (error.status === 401 || error.status === 403)) { this.close(socket); socket.close(4401, "unauthenticated"); }
      // One interruption at a device-code operation, before it charged: the
      // socket's saved address has no usable keyed name. Chat reconnects.
      else if (error instanceof DeviceAddressReconnect || checkingReplayConnector && error instanceof MailboxError && error.status === 503) {
        this.close(socket); socket.close(4401, "temporarily_unavailable");
      }
      await this.maintainAlarmAfterMessage();
    }
  }
  private async maintainAlarmAfterMessage(): Promise<void> {
    // Maintenance failures stay out of the exchange's reply path.
    try { await this.schedule(); }
    catch (error) {
      const known = error instanceof MailboxError || error instanceof CloudPlanError;
      console.log(JSON.stringify({ code: "mailbox_alarm_maintenance_failed",
        errorType: known ? error.constructor.name : "Error", errorCode: known ? error.code : "alarm_maintenance_unavailable" }));
    }
  }
  private async requirePairAdmin(pair: PairingMailbox, id: string, binding: string): Promise<void> {
    const { admin } = pair.route(id, binding);
    await this.requireLivePairAdmin(admin);
    requireThat(pair.route(id, binding).admin.id === admin.id, "stale_epoch");
  }

  private async requireLivePairAdmin(admin: Device): Promise<void> {
    const current = registry(this.store);
    if (!this.authority.enforcing || !current.list?.body.devices.some(device =>
      device.id === admin.id && device.sign_key === admin.sign_key && device.admin)) return;
    await this.authority.requireCurrent(current, admin.id);
    requireThat(registry(this.store).hash === current.hash, "stale_epoch");
  }

  private async requireLiveSession(session: Session): Promise<void> {
    await this.authority.requireCurrent(registry(this.store), session.endpoint);
    this.box.session(session.id, false);
  }

  private reservePendingSocket(binding: string, endpoint: string): void {
    const sockets = this.host.sockets().filter(socket => !this.retireLegacyReadSocket(socket) && socket.readyState === WebSocket.OPEN);
    const pending = sockets.map(socket => ({ socket, attachment: socket.deserializeAttachment() as Attachment }))
      .filter(({ attachment }) => !attachment.session && !attachment.pair && attachment.challenge)
      .sort((a, b) => a.attachment.challenge.issued - b.attachment.challenge.issued ||
        a.attachment.challenge.nonce.localeCompare(b.attachment.challenge.nonce));
    const retire = (row: typeof pending[number], reason: string) => {
      this.close(row.socket); row.socket.close(4401, "unauthenticated");
      pending.splice(pending.indexOf(row), 1); sockets.splice(sockets.indexOf(row.socket), 1);
      console.log(JSON.stringify({ code: "mailbox.auth.pending_retired", reason, count: 1 }));
    };
    for (const row of [...pending]) if (row.attachment.challenge.expires <= Date.now()) retire(row, "expired_socket");
    const own = pending.filter(row => row.attachment.challenge.binding === binding && row.attachment.challenge.endpoint === endpoint);
    while (own.length >= PENDING_AUTH_ENDPOINT_LIMIT) retire(own.shift()!, "endpoint_socket_limit");
    while (pending.length >= PENDING_AUTH_BINDING_LIMIT) retire(pending[0]!, "binding_socket_limit");
    // At the shared ceiling, only unproved member work may make room for a
    // reconnect. Existing bootstrap and authenticated sockets keep their slots.
    while (sockets.length >= MAILBOX_SOCKET_LIMIT && pending.length) retire(pending[0]!, "reconnect_capacity");
    requireAddCodeQuota(sockets.length < MAILBOX_SOCKET_LIMIT, "mailbox_socket_capacity");
  }
  // A deleted binding admits only the device that submitted its accepted proof.
  // Reuse the existing challenge verifier with an ephemeral public-key registry;
  // this never re-provisions the mailbox or authorizes an application operation.
  private authStore(challenge?: AuthChallenge): MailboxStorage {
    if (!this.store.get("deleted")) return this.store;
    const receipt = this.host.deletionReceipt?.();
    requireThat(receipt, "unauthenticated", 401);
    const store = new MemoryMailboxStorage();
    store.put("registry", { provisional: { binding: receipt.binding, expires: Date.now() + 60000,
      connector: { id: receipt.endpoint, sign_key: receipt.signKey } } });
    if (challenge) store.put(`challenge:${challenge.nonce}`, challenge, challenge.expires);
    return store;
  }
  private async authenticateDeletion(frame: AuthFrame, attachment: Attachment, provider: DeviceKeyAuthProvider): Promise<Session> {
    requireThat(frame.provider === "device-key", "forbidden", 403);
    const principal = await provider.verify(frame, Date.now());
    const receipt = this.host.deletionReceipt?.();
    requireThat(receipt && principal.binding === receipt.binding && principal.endpoint === receipt.endpoint, "forbidden", 403);
    return { ...principal, id: randomHex(32), connection: attachment.connection, origin: attachment.origin,
      epoch: receipt.epoch, listHash: receipt.listHash, provider: "device-key" };
  }
  private async deleteBinding(socket: WebSocket, frame: Record<string, unknown>, session: Session, respond: (value: unknown) => void): Promise<void> {
    cloudLog("mailbox_delete", "started");
    try {
      exact(frame, ["type", "body", "signature"]);
      exact(frame.body, ["binding", "epoch", "list_hash", "time", "nonce"]);
      requireThat(C(frame).length <= 1024, "limit_exceeded");
      const b = frame.body;
      requireThat(!(socket.deserializeAttachment() as Attachment).live && !this.live.has(session.connection), "forbidden", 403);
      gateway(b.binding); uint(b.epoch, 1); hexField(b.list_hash, 32); uint(b.time); hexField(b.nonce, 16); hexField(frame.signature, 64);
      requireThat(session.provider === "device-key" && session.binding === b.binding && session.expires > Date.now(), "forbidden", 403);
      const requestHash = await digest(C(frame));
      let receipt: MailboxDeletionReceipt;
      if (this.store.get("deleted")) {
        const old = this.host.deletionReceipt?.();
        requireThat(old && old.endpoint === session.endpoint && old.binding === b.binding && old.requestHash === requestHash, "delete_replayed", 409);
        receipt = old;
      } else {
        this.box.session(session.id);
        const list = this.box.currentList()!;
        requireThat(list.body.devices.some(d => d.id === session.endpoint), "forbidden", 403);
        requireThat(b.epoch === list.body.epoch && b.list_hash === session.listHash, "stale_epoch", 409);
        requireThat(Math.abs(Date.now() - b.time) <= 60000, "delete_expired", 409);
        await verify(list.body.owner_key, "binding-delete", b, frame.signature);
        // The final RPC orders destructive authorization against revocation;
        // the host commits its local tombstone before awaiting remote cleanup.
        await this.requireLiveSession(session);
        requireThat(Math.abs(Date.now() - b.time) <= 60000, "delete_expired", 409);
        receipt = { binding: session.binding, endpoint: session.endpoint,
          signKey: endpointKey(registry(this.store), session.endpoint, Date.now()),
          epoch: session.epoch, listHash: session.listHash, requestHash };
      }
      requireThat(this.host.deleteMailbox, "temporarily_unavailable", 503);
      const attachment = socket.deserializeAttachment() as Attachment;
      const completion = this.host.deleteMailbox(receipt);
      // The local commit is synchronous. Keep this socket for the original
      // receipt even if post-commit cleanup or its reply fails.
      if (this.store.get("deleted") && this.host.deletionReceipt?.()?.requestHash === receipt.requestHash) {
        attachment.deletionSession = session;
        socket.serializeAttachment(attachment);
      }
      await completion;
      respond({ type: "binding_delete_ok" });
      cloudLog("mailbox_delete", "ok");
    } catch (error) {
      cloudLog("mailbox_delete", "failed", { errorType: "MailboxError", errorCode: code(error) });
      throw error;
    }
  }
  /** Keyed address of one device-code operation, readied in this member store
   * before it charges. The origin readies its own store from the keyed names. */
  private async deviceAddress(address: (keys: DeviceAddressKeys) => Promise<DeviceAddress | null>): Promise<AddressIds> {
    let keys: DeviceAddressKeys, resolved: DeviceAddress | null;
    // Invalid key configuration or a saved non-label keeps the content-free
    // refusal, as at the gateway; nothing about the address or key is logged.
    try { keys = deviceAddressKeys(this.env); resolved = await address(keys); }
    catch (error) { throw error instanceof MailboxError ? error : new MailboxError("temporarily_unavailable", 503); }
    return preparedDeviceAddress(new AddCodeReadMailbox(this.store), keys, resolved);
  }
  private requestAddress(request: Request): Promise<AddressIds> {
    return this.deviceAddress(keys => requestDeviceAddress(keys, request.headers.get("cf-connecting-ip")));
  }
  /** A socket without a saved address keeps the missing-address bucket. A
   * saved identity that cannot be charged, or none because the keys were
   * unusable at connect, closes the socket (see `message`) once keys work. */
  private savedAddress(attachment: Attachment): Promise<AddressIds> {
    return this.deviceAddress(async keys => attachment.ip ? savedDeviceAddress(keys, attachment.ip) : attachment.ipUnavailable ? null : requestDeviceAddress(keys, null));
  }
  /** The address of an `addressFreeCleanup` frame. Its first owned completion
   * charges nothing, so an unresolvable address only marks the principal
   * (`ipRefused`, its saved `ip` never charged) and the origin refuses just a
   * charge with 503. `refused` then gives that refusal the socket's outcome:
   * the one interruption for a stale address, an open socket otherwise. */
  private async cleanupAddress(saved: Promise<AddressIds>, attachment: Attachment): Promise<{ ip: AddressIds; ipRefused?: true; refused?: unknown }> {
    try { return { ip: await saved }; }
    catch (refused) { return { ip: attachment.ip ?? "", ipRefused: true, refused }; }
  }
  private async readRequest(value: unknown, binding: string, origin: string, ip: AddressIds): Promise<unknown> {
    const reads = new AddCodeReadMailbox(this.store);
    return reads.observed("admission", async () => {
      const hub = this.env.GATEWAY_RELAY.getByName(addCodeObjectName(origin));
      const result = this.r6Recovery(value) ? await hub.addAutoReadAdmission(origin, ip) : await hub.addCodeReadAdmission(origin, ip);
      if (!result.ok) throw new MailboxError(result.code, result.status);
      const response = await reads.request(value, binding, ip);
      this.wakeAddCodeWork();
      return response;
    });
  }
  private async readFetch(request: Request, url: URL): Promise<Response> {
    const reads = new AddCodeReadMailbox(this.store);
    return reads.observed("ingress", async () => {
      requireThat(addCodeEnabled(this.env) || hasGroups(this.store), "not_found", 404);
      console.log(JSON.stringify({ code: "add_code.mode.observed", enabled: true }));
      requireThat(["status", "terminal"].some(name => url.pathname === `/e2e/v6/add-code/${name}`), "not_found", 404);
      requireThat([...url.searchParams.keys()].join(",") === "binding");
      const binding = url.searchParams.get("binding")!; gateway(binding);
      requireThat(!this.store.get("deleted") && registry(this.store).provisional.binding === binding, "unavailable", 404);
      const ip = await this.requestAddress(request);
      requireThat(request.method === "POST");
      const terminal = url.pathname.endsWith("/terminal");
      const value = decode(await boundedBody(request, terminal ? 2048 : 1024));
      exact(value, ["type", "request"]);
      requireThat(value.type === (terminal ? "add_terminal_fetch" : "add_code_join_status"));
      const result = await this.readRequest(value, binding, url.origin, ip);
      await this.schedule();
      return Response.json(result, { headers: { "cache-control": "no-store" } });
    });
  }
  private rejectAuth(error: unknown, stage: "challenge" | "proof"): string {
    const reason = authRejectionReason(error);
    console.log(JSON.stringify({ code: "mailbox.auth.rejected", reason, stage, errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: code(error) }));
    return reason;
  }
  private async frame(socket: WebSocket, frame: Record<string, unknown>, session: Session, respond: (value: unknown) => void): Promise<void> {
    requireThat(session.epoch !== 0 || frame.type === "register", "forbidden", 403);
    if (typeof frame.type === "string" && frame.type.startsWith("add_auto_")) { await this.autoFrame(socket, frame, session, respond); return; }
    if (frame.type === "add_code_rpc") {
      exact(frame, ["type", "request_id", "frame"]); hexField(frame.request_id, 16);
      requireThat(C(frame).length <= 160000, "limit_exceeded", 413);
      const attachment = socket.deserializeAttachment() as Attachment;
      requireThat(!this.r6Recovery(frame.frame, attachment), "not_found", 404);
      requireThat(attachment.codeWork && !attachment.live && session.endpoint === this.box.currentList()?.body.connector.id, "forbidden", 403);
      requireThat(frame.frame && typeof frame.frame === "object" && !Array.isArray(frame.frame));
      const inner = frame.frame as Record<string, unknown>;
      requireThat(["add_code_offer_publish", "add_code_ticket_register", "add_code_ticket_close", "add_code_ticket_poll", "add_code_ticket_result", "add_code_status_register", "add_code_plan_register", "add_code_read_poll", "add_code_read_result", "add_code_notice"].includes(String(inner.type)), "unknown_operation");
      try {
        await this.frame(socket, inner, session, response => respond({ type: "add_code_rpc_result", request_id: frame.request_id, response }));
      } catch (error) {
        // This boundary owns correlated failures; the App reader must never
        // see an uncorrelated error for independently queued connector work.
        console.log(JSON.stringify({ code: "add_code.work.failed", errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: code(error) }));
        respond({ type: "add_code_rpc_result", request_id: frame.request_id,
          ...(error instanceof AddCodeQuotaError ? { quota_scope: error.quotaScope } : {}),
          response: { type: "error", code: code(error) } });
        // The one interruption, as in `message`; a configuration failure keeps the socket.
        if (error instanceof DeviceAddressReconnect) { this.close(socket); socket.close(4401, "temporarily_unavailable"); }
      }
      return;
    }
    if (frame.type === "add_code_offer_publish") {
      exact(frame, ["type", "ticket_id", "header", "pair_id", "envelope"]);
      requireThat((socket.deserializeAttachment() as Attachment).codeWork, "forbidden", 403);
      // Registration must commit before delivery permits A to publish the
      // sealed rendezvous. Both operations use their unchanged r6 validators.
      await this.frame(socket, { type: "add_code_ticket_register", ticket_id: frame.ticket_id, header: frame.header }, session, () => {});
      await this.frame(socket, { type: "pair", pair_id: frame.pair_id, envelope: frame.envelope }, session, () => {});
      respond({ type: "add_code_offer_published", ticket_id: frame.ticket_id, pair_id: frame.pair_id, id: (frame.envelope as Envelope).header.id });
      return;
    }
    if (frame.type === "add_code_work_subscribe") {
      exact(frame, ["type", "request_id"]); hexField(frame.request_id, 16);
      const attachment = socket.deserializeAttachment() as Attachment;
      requireThat(addCodeEnabled(this.env) && !attachment.live && !this.live.has(session.connection) && session.endpoint === this.box.currentList()?.body.connector.id, "forbidden", 403);
      this.box.session(session.id);
      attachment.codeWork = frame.request_id; socket.serializeAttachment(attachment);
      respond({ type: "add_code_work_ready", request_id: frame.request_id });
      console.log(JSON.stringify({ code: "add_code.work.negotiated", count: 1 }));
      return;
    }
    if (frame.type === "add_code_subscribe" || frame.type === "add_code_notice") {
      if (frame.type === "add_code_notice") requireThat(!this.r6Recovery(frame), "not_found", 404);
      requireThat(addCodeEnabled(this.env) || this.r6Recovery(frame, socket.deserializeAttachment() as Attachment), "not_found", 404);
      const attachment = socket.deserializeAttachment() as Attachment;
      const list = this.box.currentList();
      requireThat(list && session.endpoint === list.body.connector.id && !attachment.live && !this.live.has(session.connection), "forbidden", 403);
      this.box.session(session.id);
      console.log(JSON.stringify({ code: "add_code.mode.observed", enabled: true }));
      if (frame.type === "add_code_subscribe") {
        exact(frame, ["type", "revision"]); requireThat(frame.revision === 6, "unsupported_version");
        respond({ type: "add_code_ready", revision: 6, channels: ["ticket", "status", "survivor_evidence"] });
      } else {
        const result = await new AddCodeReadMailbox(this.store).notice(frame, session, list, () => { this.box.session(session.id); });
        respond(result);
        this.forwardPair(frame as unknown as PairFrame);
      }
      return;
    }
    if (addCodeReadMember(frame.type)) {
      if (["add_code_status_register", "add_code_plan_register"].includes(String(frame.type))) {
        const pair = (frame.route as { pair_id?: string } | undefined)?.pair_id;
        requireThat(!pair || !groupedPair(this.store, pair), "not_found", 404);
      }
      requireThat(addCodeEnabled(this.env) || this.r6Recovery(frame, socket.deserializeAttachment() as Attachment), "not_found", 404);
      console.log(JSON.stringify({ code: "add_code.mode.observed", enabled: true }));
      const attachment = socket.deserializeAttachment() as Attachment;
      requireThat(!attachment.live && !this.live.has(session.connection), "forbidden", 403);
      const ip = await this.savedAddress(attachment);
      const list = this.box.currentList(); requireThat(list, "unavailable", 404);
      const result = await new AddCodeReadMailbox(this.store).member(frame, this.box.session(session.id), list, () => { this.box.session(session.id); }, ip, !!attachment.codeWork, undefined, false, true);
      respond(result);
      if (frame.type === "add_code_status_fetch") this.wakeAddCodeWork();
      return;
    }
    if (typeof frame.type === "string" && frame.type.startsWith("add_code_")) {
      if (frame.type !== "add_code_delete") requireThat(!this.r6Recovery(frame), "not_found", 404);
      requireThat(addCodeEnabled(this.env) || this.r6Recovery(frame, socket.deserializeAttachment() as Attachment), "not_found", 404);
      const attachment = socket.deserializeAttachment() as Attachment;
      const current = this.box.session(session.id), list = this.box.currentList();
      requireThat(list && !attachment.live && !this.live.has(session.connection), "forbidden", 403);
      const connector = current.endpoint === list.body.connector.id;
      const admin = list.body.devices.some(d => d.id === current.endpoint && d.admin);
      requireThat(connector || admin || frame.type === "add_code_delete", "forbidden", 403);
      console.log(JSON.stringify({ code: "add_code.mode.observed", enabled: true }));
      const { ip, ipRefused, refused } = addressFreeCleanup(frame) ? await this.cleanupAddress(this.savedAddress(attachment), attachment) : { ip: await this.savedAddress(attachment) };
      const originKey = `add-code-origin:${await digest(utf8(session.origin))}`;
      this.box.session(session.id);
      requireAddCodeQuota(!!this.store.get(originKey) || this.store.scan("add-code-origin:", 8).length < 8, "origin_capacity");
      this.store.put(originKey, { origin: session.origin, binding: current.binding });
      const result = await this.env.GATEWAY_RELAY.getByName(addCodeObjectName(session.origin)).addCodeMember(frame, {
        binding: current.binding, endpoint: current.endpoint, principal: connector ? list.body.connector.sign_key : list.body.devices.find(d => d.id === current.endpoint)!.sign_key, connector, admin,
        account: registry(this.store).provisional.accountId, ip, ...ipRefused ? { ipRefused } : {}, push: !!attachment.codeWork,
      }, session.origin);
      this.box.session(session.id);
      if (!result.ok) {
        if (refused && result.status === 503) throw refused;
        if ("quotaScope" in result && result.quotaScope) throw new AddCodeQuotaError(result.quotaScope);
        throw new MailboxError(result.code, result.status);
      }
      if (frame.type === "add_code_ticket_close" && typeof frame.ticket_id === "string") {
        const id = this.store.get<string>(`adc7-bind:ticket:${frame.ticket_id}`);
        if (id) { const binding = new AddAutoBinding(this.store), g = binding.group(id); g.closed = true; g.completed ||= frame.completed === true; this.store.put("adc7-bind:group:" + id, g); const pairs = new PairingMailbox(this.store); pairs.fence(g.route.r6.pair_id); pairs.fence(g.route.r7.pair_id); }
      }
      respond(result.value); return;
    }
    if (frame.type === "pair") {
      const current = this.box.session(session.id), list = this.box.currentList();
      requireThat(list && !this.live.has(session.connection) && current.endpoint === list.body.connector.id, "forbidden", 403);
      const attachment = socket.deserializeAttachment() as Attachment;
      const routed = await this.cloudWrite(C(frame).length, () => new PairingMailbox(this.store).publish(frame, session.binding, session.endpoint, list, true, () => {
        this.box.session(session.id);
        requireThat(autoEnabled(this.env) && addCodeEnabled(this.env), "not_found", 404);
        requireThat(attachment.autoReady && attachment.autoWork && attachment.autoLease, "not_found", 404);
        new AddAutoControl(this.store).check(attachment.autoLease, true);
      }, async admin => {
        await this.requireLivePairAdmin(admin);
        this.box.session(session.id);
      }));
      this.box.session(session.id);
      this.forwardPair(routed); await this.maintainAlarmAfterMessage(); return;
    }
    if (frame.type === "binding_delete") { await this.deleteBinding(socket, frame, session, respond); return; }
    requireThat(!this.store.get("deleted"), "forbidden", 403);
    let result: unknown, writeBytes = 0;
    let wake: { sender: string; recipients: string[] } | undefined;
    if (frame.type === "wake_subscribe") {
      exact(frame, ["extension", "type"]);
      const attachment = socket.deserializeAttachment() as Attachment;
      requireThat(frame.extension === "mailbox_wake_v1", "invalid_shape");
      requireThat(!attachment.live && !this.live.has(session.connection) && session.endpoint === this.box.currentList()?.body.connector.id, "forbidden", 403);
      this.box.session(session.id);
      attachment.wake = true;
      requireThat(C(attachment).length <= 2048, "limit_exceeded");
      socket.serializeAttachment(attachment);
      respond({ extension: "mailbox_wake_v1", type: "wake_ready" });
      console.log(JSON.stringify({ code: "mailbox_wake_negotiated", count: 1 }));
      return;
    }
    if (["register", "blob_reserve", "server_alerts"].includes(String(frame.type))) {
      const token = typeof frame.service_grant === "string" ? frame.service_grant : null;
      const proof = frame.service_proof as RelayGrantProof | undefined;
      delete frame.service_grant; delete frame.service_proof;
      const connector = registry(this.store).provisional.connector.id === session.endpoint;
      const extra = frame.type === "blob_reserve" && Number.isSafeInteger(frame.chunks) ? Number(frame.chunks) * 65552 : C(frame).length + 16384;
      writeBytes = extra;
      if (frame.type === "register") await this.box.registrationDevices(frame.list);
      const admits = frame.type !== "server_alerts" || frame.enabled === true;
      if (admits && (!connector || token)) {
        const key = endpointKey(registry(this.store), session.endpoint, Date.now());
        const deviceKey = encode64(Uint8Array.from(key.match(/../g)!, pair => parseInt(pair, 16)));
        const grant = proof && token ? await proveRelayGrant(`mailbox ${session.binding} ${await digest(C(frame))}`, token, proof, this.env) : await readRelayGrant(token, deviceKey, this.env);
        await this.box.plan.admit(grant, async () => {
          if (frame.type !== "server_alerts" || grant?.limits.paid_writes) await this.host.budget?.().reserve(frame.type === "server_alerts" ? 0 : extra);
        });
      } else if (frame.type !== "server_alerts") await this.host.budget?.().reserve(extra);
    }
    if (frame.type === "live_open") {
      exact(frame, ["type", "extension"]);
      requireThat(frame.extension === "desktop_stream_v1", "downgrade_refused");
      this.box.session(session.id);
      this.live.open(session.connection, session.binding, session.endpoint);
      const attachment = socket.deserializeAttachment() as Attachment;
      attachment.live = true; socket.serializeAttachment(attachment);
      respond({ type: "live_ready", extension: "desktop_stream_v1" });
      console.log(JSON.stringify({ code: "desktop_live_open_ok" }));
      return;
    }
    if (this.live.has(session.connection)) {
      this.box.session(session.id);
      try {
        if (frame.type === "live_send") {
          exact(frame, ["type", "recipient", "packet"]);
          const list = this.box.currentList()!;
          const targets = session.endpoint === list.body.connector.id ? list.body.devices.map(d => d.id) : [list.body.connector.id];
          requireThat(targets.includes(frame.recipient as string), "forbidden", 403);
          this.live.send(session.connection, frame.recipient as string, frame.packet as string);
          result = { type: "live_sent" };
        } else {
          requireThat(frame.type === "live_pull", "downgrade_refused"); exact(frame, ["type"]);
          result = { type: "live_packet", packet: this.live.pull(session.connection) };
        }
        respond(result);
      } catch (error) {
        const offline = error instanceof LivePeerOfflineError;
        console.log(JSON.stringify({ code: "desktop_live_io_blocked", errorType: offline ? "LivePeerOfflineError" : "Error", errorCode: offline ? "live_offline" : "live_io_rejected" }));
        // The connector route is shared. A departed recipient cannot retire it.
        if (offline) throw new MailboxError("live_offline");
        this.live.close(session.connection);
        if (error instanceof MailboxError) throw error;
        throw new MailboxError("limit_exceeded");
      }
      return;
    }
    requireThat(!(socket.deserializeAttachment() as Attachment).live, "unauthenticated", 401);
    requireThat(!String(frame.type).startsWith("live_"), "downgrade_refused");
    switch (frame.type) {
      case "push_target": {
        cloudLog("mailbox_push_registration", "started");
        try {
          exact(frame, ["type", "body"]); exact(frame.body, ["target"]);
          requireThat(C(frame).length <= 12352, "limit_exceeded");
          this.box.setPushTarget(session.id, frame.body.target);
          cloudLog("mailbox_push_registration", "ok", { cleared: frame.body.target === null });
          result = { type: "push_target_ok" }; break;
        } catch (error) {
          cloudLog("mailbox_push_registration", "failed", { errorType: "MailboxError", errorCode: code(error) });
          throw error;
        }
      }
      case "server_alerts": {
        exact(frame, ["type", "enabled", "quiet_time_zone", "muted_until"]);
        requireThat(this.box.currentList()!.body.devices.some(d => d.id === session.endpoint), "forbidden", 403);
        requireThat(typeof frame.enabled === "boolean" && (frame.quiet_time_zone === null || typeof frame.quiet_time_zone === "string") && Number.isSafeInteger(frame.muted_until));
        requireThat(this.host.configureAlerts, "temporarily_unavailable", 503);
        await this.host.configureAlerts(session.binding, { id: session.endpoint, alertEntitled: frame.enabled, ...(frame.quiet_time_zone ? { quietTimeZone: frame.quiet_time_zone as string } : {}) }, frame.muted_until as number);
        result = { type: "server_alerts_configured" }; break;
      }
      case "register":
        exact(frame, ["type", "list"]); requireThat(C(frame).length <= 40960, "limit_exceeded");
        result = await this.cloudWrite(writeBytes, () => this.box.register(session.id, frame.list));
        this.invalidateSockets(); break;
      case "publish": {
        const token = typeof frame.service_grant === "string" ? frame.service_grant : null;
        const proof = frame.service_proof as RelayGrantProof | undefined;
        delete frame.service_grant; delete frame.service_proof;
        exact(frame, ["type", "envelope"]);
        const extra = C(frame).length + 16384;
        const publish = async () => {
          const h = (frame.envelope as Envelope | null)?.header;
          // Replaying an existing receipt is a read, even with an exhausted
          // shared pool or an expired write grant. Verify the exact wire again.
          if (h && this.store.get(`receipt:${h.sender}:${h.id}`)) return this.box.publishWithStatus(session.id, frame.envelope);
          // A swept receipt still has a stream fence. Let the mailbox validate
          // and reject that retry before a quota refusal can mask the conflict.
          if (h && h.seq <= (this.store.get<number>(`stream:${String(h.epoch).padStart(16, "0")}:${h.sender}`) ?? 0)) return this.box.publishWithStatus(session.id, frame.envelope);
          const connector = registry(this.store).provisional.connector.id === session.endpoint;
          if (!connector || token) {
            const key = endpointKey(registry(this.store), session.endpoint, Date.now());
            const deviceKey = encode64(Uint8Array.from(key.match(/../g)!, pair => parseInt(pair, 16)));
            const grant = proof && token ? await proveRelayGrant(`mailbox ${session.binding} ${await digest(C(frame))}`, token, proof, this.env) : await readRelayGrant(token, deviceKey, this.env);
            await this.box.plan.admit(grant, async () => { await this.host.budget?.().reserve(extra); });
          } else await this.host.budget?.().reserve(extra);
          return this.cloudWrite(extra, () => this.box.publishWithStatus(session.id, frame.envelope));
        };
        let committed: Awaited<ReturnType<Mailbox["publishWithStatus"]>>;
        try { committed = await publish(); }
        catch (error) {
          // A confirmed storage refusal permits only the bounded ciphertext
          // reply lane. Auth, malformed input and authority outages still fail.
          const capacity = error instanceof CloudPlanError && error.code === "cloud_storage_quota_exceeded" || error instanceof MailboxError && error.code === "quota_exceeded";
          if (!capacity || !this.box.drainEligible(frame.envelope)) throw error;
          committed = await this.box.publishWithStatus(session.id, frame.envelope, true);
        }
        result = committed.stored;
        if (committed.inserted) wake = committed;
        break;
      }
      case "fetch":
        exact(frame, ["type", "epoch", "sender", "after", "limit"]); requireThat(C(frame).length <= 1024, "limit_exceeded");
        result = this.box.fetch(session.id, frame.epoch as number, frame.sender as string, frame.after as number, frame.limit as number);
        // Only the foreground actor multiplexes unsolicited notices. Older
        // readers first expect exact authentication/list synchronization replies.
        const attachment = socket.deserializeAttachment() as Attachment;
        attachment.codeNoticeReady = true; socket.serializeAttachment(attachment);
        break;
      case "erase":
        exact(frame, ["type", "epoch", "sender", "through"]); requireThat(C(frame).length <= 1024, "limit_exceeded");
        result = this.box.erase(session.id, frame.epoch as number, frame.sender as string, frame.through as number); break;
      case "lists":
        exact(frame, ["type", "after_epoch", "limit"]); result = this.box.lists(session.id, frame.after_epoch as number, frame.limit as number); break;
      case "blob_reserve":
        exact(frame, ["type", "file_id", "chunks", "recipients"]); result = await this.cloudWrite(writeBytes, async () => this.box.reserve(session.id, frame.file_id as string, frame.chunks as number, frame.recipients as string[])); break;
      case "recovery": {
        exact(frame, ["type", "hint"]); const hint = await this.box.recovery(session.id, frame.hint);
        for (const peer of this.host.sockets()) {
          const a = peer.deserializeAttachment() as Attachment;
          if (a.session && !a.live) { const s = this.box.session(a.session); if (s.endpoint !== session.endpoint) peer.send(canonical({ type: "recovery", hint })); }
        }
        result = { type: "recovery", hint }; break;
      }
      default: throw new MailboxError("unknown_operation");
    }
    // Register invalidates the WSS session; reconnect and fetch its signed chain.
    if (frame.type !== "register") respond(result);
    if (frame.type === "fetch") {
      const device = this.box.currentList()?.body.devices.find(d => d.id === session.endpoint);
      if (device) this.replayAutoNotices(socket, device);
    }
    if (wake) this.wakeConnectors(wake.sender, wake.recipients);
  }
  private r6Recovery(value: unknown, attachment?: Attachment): boolean {
    if (!value || typeof value !== "object") return false;
    const f = value as Record<string, unknown>;
    if (f.type === "add_code_rpc") return this.r6Recovery(f.frame, attachment);
    const body = (f.request as { body?: { pair_id?: unknown } } | undefined)?.body;
    const pair = f.pair_id ?? (f.route as { pair_id?: unknown } | undefined)?.pair_id ?? body?.pair_id;
    if (typeof pair === "string" && /^[0-9a-f]{32}$/.test(pair)) return !!groupedPair(this.store, pair);
    const ticket = f.ticket_id ?? (f.packet as { header?: { ticket_id?: unknown } } | undefined)?.header?.ticket_id;
    if (typeof ticket === "string" && /^[0-9a-f]{32}$/.test(ticket)) return !!this.store.get(`adc7-bind:ticket:${ticket}`);
    if (attachment?.session && ["add_code_read_poll", "add_code_read_result", "add_code_work_subscribe"].includes(String(f.type))) return false;
    return false;
  }
  private async autoFrame(socket: WebSocket, frame: Record<string, unknown>, session: Session, respond: (value: unknown) => void): Promise<void> {
    let attachment = socket.deserializeAttachment() as Attachment;
    const binding = new AddAutoBinding(this.store), control = new AddAutoControl(this.store);
    const sessionCheck = () => { binding.available(); const s = this.box.session(session.id); requireThat(s.connection === attachment.connection, "unauthenticated", 401); };
    const recheck = () => {
      sessionCheck(); requireThat(attachment.autoLease, "forbidden", 403); control.check(attachment.autoLease);
      if (attachment.autoLease.mode === "creation" && (!autoEnabled(this.env) || !addCodeEnabled(this.env))) { control.restrict(attachment.autoLease); throw new MailboxError("not_found", 404); }
    };
    const propagate = async (origin: string, lease: AutoLease) => {
      try {
        const response = await this.env.GATEWAY_RELAY.getByName(addCodeObjectName(origin)).addAutoControl(origin, session.binding, lease);
        sessionCheck(); control.check(lease); if (!response.ok) throw new MailboxError(response.code, response.status);
      } catch (error) { throw error instanceof MailboxError ? error : new MailboxError("temporarily_unavailable", 503); }
    };
    // Only an operation that charges the socket's address resolves it (#3239):
    // setup, probes and wakes need none, so neither a saved address missing an
    // active key's name nor an unusable key configuration refuses them.
    let saved: Promise<AddressIds> | undefined;
    const address = async () => { const ip = await (saved ??= this.savedAddress(attachment)); sessionCheck(); return ip; };
    sessionCheck(); const list = this.box.currentList(); requireThat(list && !attachment.live && !this.live.has(session.connection), "forbidden", 403);
    const connector = session.endpoint === list.body.connector.id, admin = list.body.devices.some(d => d.id === session.endpoint && d.admin);
    const p = { binding: session.binding, endpoint: session.endpoint, connector, admin, principal: connector ? list.body.connector.sign_key : list.body.devices.find(d => d.id === session.endpoint)?.sign_key, account: registry(this.store).provisional.accountId };
    if (frame.type === "add_auto_subscribe" || frame.type === "add_auto_recovery_subscribe") {
      await autoObserved("negotiate", Date.now, async () => {
        requireThat(connector, "forbidden", 403);
        exact(frame, ["type", "revision", "confirmation", "capability"]); same([frame.revision, frame.confirmation, frame.capability], [7, MODE.confirmation, MODE.capability]);
        requireThat(!attachment.autoRequest || attachment.autoRequest === frame.type, "forbidden", 403);
        const lease = control.begin(attachment.connection, String(frame.type), frame.type === "add_auto_subscribe" && autoEnabled(this.env) && addCodeEnabled(this.env));
        attachment.autoLease = { generation: lease.generation, mode: lease.mode, connection: lease.connection }; socket.serializeAttachment(attachment);
        await control.propagate(lease, propagate); recheck();
        attachment.autoReady = true; attachment.autoRequest = String(frame.type); socket.serializeAttachment(attachment);
        console.log(JSON.stringify({ code: `add_auto.negotiate.${lease.mode === "recovery" ? "degraded" : "progress"}`, phase: lease.mode, mode: lease.mode, count: Number(autoEnabled(this.env)), retryCount: Number(addCodeEnabled(this.env)), ...(lease.mode === "recovery" ? { errorType: "Capability", errorCode: "upgrade_required" } : {}) }));
        respond({ type: lease.mode === "creation" ? "add_auto_ready" : "add_auto_recovery_ready", revision: 7, confirmation: MODE.confirmation, capability: MODE.capability, channels: ["ticket", "status", "survivor_evidence"], grouped: true });
      }); return;
    }
    if (frame.type === "add_auto_work_subscribe") {
      recheck(); exact(frame, ["type", "request_id"]); hexField(frame.request_id, 16); requireThat(connector && attachment.autoReady, "forbidden", 403);
      attachment.autoWork = frame.request_id; attachment.autoWakePending = false; socket.serializeAttachment(attachment); respond({ type: "add_auto_work_ready", request_id: frame.request_id }); this.wakeAddAutoWork(); return;
    }
    if (!connector && ["add_auto_group_put", "add_auto_group_inspect"].includes(String(frame.type))) {
      const current = control.current(); attachment.autoLease = current && { generation: current.generation, mode: current.mode, connection: current.connection };
    }
    const remote = async (inner: unknown): Promise<unknown> => {
      const { ip, ipRefused, refused } = addressFreeCleanup(inner) ? await this.cleanupAddress(saved ??= this.savedAddress(attachment), attachment) : { ip: await address() };
      recheck(); const key = `add-code-origin:${await digest(utf8(session.origin))}`; recheck();
      requireAddCodeQuota(!!this.store.get(key) || this.store.scan("add-code-origin:", 8).length < 8, "origin_capacity");
      const lease = attachment.autoLease ?? control.current(); requireThat(lease, "not_found", 404);
      control.associate(key, session.origin, session.binding, lease);
      await control.propagate(lease, propagate); recheck();
      const origin = this.env.GATEWAY_RELAY.getByName(addCodeObjectName(session.origin));
      const result = await origin.addAutoMember(inner, { ...p, ip, ...ipRefused ? { ipRefused } : {}, auto: lease }, session.origin);
      if (this.store.get("deleted")) { await origin.addCodeDeleteBinding(session.origin, session.binding); throw new MailboxError("unavailable", 404); }
      recheck(); if (!result.ok) throw refused && result.status === 503 ? refused : new MailboxError(result.code, result.status); return result.value;
    };
    const handle = async (inner: Record<string, unknown>): Promise<unknown> => {
      recheck(); const recovery = attachment.autoLease!.mode === "recovery", type = inner.type;
      if (type === "add_auto_packet_probe") {
        exact(inner,["type","revision"]); requireThat(inner.revision === 7);
        return {type:"add_auto_packet_ready",revision:7};
      }
      if (type === "add_auto_terminal_probe") {
        exact(inner,["type","revision","disposition"]); requireThat(inner.revision === 7 && inner.disposition === "no_admissions"); requireThat(C(inner).length <= 128,"limit_exceeded",413);
        const lease = control.probe(attachment.autoLease!); attachment.autoLease = { generation: lease.generation, connection: lease.connection, mode: lease.mode, terminal: true }; socket.serializeAttachment(attachment);
        await control.propagate(lease, propagate); recheck();
        // Existing associations need the same generation's support bit as new ones.
        for (const row of this.store.scan<{origin: string}>("add-code-origin:",8)) { await propagate(row.value.origin,attachment.autoLease!); recheck(); }
        return { type: "add_auto_terminal_ready", revision: 7, disposition: "no_admissions" };
      }
      if (type === "add_auto_terminal_fence" || type === "add_auto_group_terminal") return binding.terminal(inner,remote,recheck);
      if (type === "add_auto_group_register") requireThat(control.current()?.terminal === true, "not_found",404);
      if (type === "add_auto_legacy_recover") return this.autoLegacy(inner, session, list, recheck, remote, recovery, await address());
      if (type === "add_auto_group_register") { exact(inner, ["type", "route"]); return binding.register(inner.route, { ...p, ip: await address(), auto: attachment.autoLease! }, list, session.listHash, remote, recheck, recovery); }
      if (type === "add_auto_context_register") { exact(inner, ["type", "context"]); return binding.context(inner.context, list, recheck, remote, recovery); }
      if (type === "add_auto_plan_register") { exact(inner, ["type", "route"]); return binding.plan(inner.route, list, session.listHash, recheck, recovery); }
      if (type === "add_auto_group_close") { exact(inner, ["type", "group_id", "route_hash", "completed"]); return binding.close(inner.group_id, inner.route_hash, inner.completed, remote, recheck); }
      if (type === "add_auto_read_poll") { exact(inner, ["type", "channel", "limit"]); return binding.poll(inner.channel, inner.limit); }
      if (type === "add_auto_read_result") {
        const response = await autoObserved("read", Date.now, () => binding.result(inner, () => ({ list: this.box.currentList()!, head: this.box.session(session.id).listHash }))); this.deliverAutoReads(); return response;
      }
      if (type === "add_auto_notice") { const response = await binding.notice(inner, list, recheck); this.forwardAutoNotice(inner); return response; }
      requireThat(["add_auto_packet_poll", "add_auto_packet_terminal_store", "add_auto_group_inspect", "add_auto_ticket_poll", "add_auto_ticket_fence", "add_auto_ticket_refusal", "add_auto_ticket_result"].includes(String(type)), "unknown_operation"); return remote(inner);
    };
    if (frame.type === "add_auto_rpc") {
      // This is the sole connector reply boundary, including shape and quota
      // failures. No error from this path enters the ordinary App reply stream.
      let requestId: string | undefined;
      try {
        hexField(frame.request_id, 16); requestId = frame.request_id; exact(frame, ["type", "request_id", "frame"]); requireThat(C(frame).length <= 280000, "limit_exceeded", 413);
        recheck(); requireThat(connector && attachment.autoReady && attachment.autoWork && !attachment.autoRpc, attachment.autoRpc ? "request_in_flight" : "forbidden", attachment.autoRpc ? 409 : 403);
        requireThat(frame.frame && typeof frame.frame === "object" && !Array.isArray(frame.frame));
        requireThat(["add_auto_packet_probe", "add_auto_packet_poll", "add_auto_packet_terminal_store", "add_auto_terminal_probe", "add_auto_terminal_fence", "add_auto_group_terminal", "add_auto_group_register", "add_auto_group_inspect", "add_auto_group_close", "add_auto_context_register", "add_auto_plan_register", "add_auto_ticket_poll", "add_auto_ticket_fence", "add_auto_ticket_refusal", "add_auto_ticket_result", "add_auto_read_poll", "add_auto_read_result", "add_auto_notice", "add_auto_legacy_recover"].includes(String((frame.frame as Record<string, unknown>).type)), "unknown_operation");
        // The two probes charge nothing, and a group close charges only at the
        // origin and only when repeated (`addressFreeCleanup`). Every other
        // operation charges the address here or at the origin, so it is
        // resolved before admission.
        const free = ["add_auto_packet_probe", "add_auto_terminal_probe"].includes(String((frame.frame as Record<string, unknown>).type)) || addressFreeCleanup(frame.frame);
        const ip = free ? undefined : await address();
        // Other events of this socket may have saved its attachment meanwhile.
        attachment = socket.deserializeAttachment() as Attachment; recheck(); requireThat(!attachment.autoRpc, "request_in_flight", 409);
        control.operation(attachment.autoLease!, requestId, String((frame.frame as Record<string, unknown>).type), "admitted");
        attachment.autoRpc = requestId; attachment.autoWakePending = false; socket.serializeAttachment(attachment);
        if (attachment.autoLease!.mode === "creation") { await control.propagate(attachment.autoLease!, propagate); recheck(); }
        const inner = frame.frame as Record<string, unknown>;
        // Both sibling modes spend one admission in the shared binding budget.
        // The inner r6 handler retains all checks and skips only this debit.
        const legacyPoll = inner.type === "add_auto_legacy_recover" && (inner.frame as Record<string, unknown> | undefined)?.type === "add_code_read_poll";
        if (ip !== undefined && inner.type !== "add_auto_group_close") binding.work({ ...p, ip }, legacyPoll || ["add_auto_packet_poll", "add_auto_ticket_poll", "add_auto_read_poll", "add_auto_group_inspect"].includes(String(inner.type)));
        const response = await handle(frame.frame as Record<string, unknown>); recheck(); control.operation(attachment.autoLease!, requestId, String((frame.frame as Record<string, unknown>).type), "completed"); respond({ type: "add_auto_rpc_result", request_id: requestId, response });
      } catch (error) {
        console.log(JSON.stringify({ code: "add_auto.publish.blocked", errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: error instanceof MailboxError ? error.code : "temporarily_unavailable" }));
        respond(requestId ? { type: "add_auto_rpc_result", request_id: requestId, response: { type: "error", code: error instanceof MailboxError ? error.code : "temporarily_unavailable" } } : { type: "error", code: "invalid_shape" });
        if (attachment.autoLease?.mode === "creation" && (!autoEnabled(this.env) || !addCodeEnabled(this.env) || control.current()?.generation !== attachment.autoLease.generation)) { this.close(socket); socket.close(4400, "not_found"); }
        // The one interruption, as in `message`: a saved address without the
        // active names, refused before admission or any charge.
        else if (error instanceof DeviceAddressReconnect) { this.close(socket); socket.close(4401, "temporarily_unavailable"); }
      } finally { const a = socket.deserializeAttachment() as Attachment; if (a.autoRpc === requestId) { delete a.autoRpc; socket.serializeAttachment(a); } }
      return;
    }
    if (frame.type === "add_auto_group_put" || frame.type === "add_auto_group_inspect") {
      requireThat(admin && !connector, "forbidden", 403);
      const g = binding.group(frame.group_id); requireThat(g.route.requester.id === session.endpoint && list.body.devices.some(d => d.id === session.endpoint && d.admin && d.sign_key === g.route.requester.sign_key), "forbidden", 403);
      recheck();
      if (frame.type === "add_auto_group_put") requireThat(control.current()?.terminal === true, "not_found",404);
      const response = await remote(frame); recheck(); respond(response); if (frame.type === "add_auto_group_put") this.wakeAddAutoWork(); return;
    }
    if (frame.type === "add_auto_member_fetch") { respond(await this.autoReadRequest(frame, session.binding, session.origin, await address(), session)); return; }
    throw new MailboxError("forbidden", 403);
  }
  private async autoLegacy(frame: Record<string, unknown>, session: Session, list: import("./wire").SignedList, recheck: () => void, remote: (frame: unknown) => Promise<unknown>, recovery: boolean, ip: AddressIds): Promise<unknown> {
    exact(frame, ["type", "group_id", "frame"]); hexField(frame.group_id, 16);
    requireThat(frame.frame && typeof frame.frame === "object" && !Array.isArray(frame.frame));
    const inner = frame.frame as Record<string, unknown>;
    requireThat(["add_code_status_register", "add_code_plan_register", "add_code_ticket_result", "add_code_read_poll", "add_code_read_result", "add_code_notice"].includes(String(inner.type)), "unknown_operation");
    requireThat(C(inner).length <= 160000, "limit_exceeded", 413);
    const group = new AddAutoBinding(this.store).group(frame.group_id), context = group.context;
    requireThat(context?.selected_revision === 6, "unavailable", 404); recheck();
    const route = inner.route as { pair_id?: unknown } | undefined;
    if (route) same(route.pair_id, context.pair_id);
    let response: unknown;
    if (inner.type === "add_code_ticket_result") {
      same(inner.packet_hash, context.packet_hash);
      same((inner.packet as { header?: { ticket_id?: string } })?.header?.ticket_id, group.route.r6.ticket_id);
      requireThat(this.store.get(`adc-read:status:${context.pair_id}`), "unavailable", 404);
      response = await remote(inner);
    } else if (inner.type === "add_code_notice") {
      same(inner.pair_id, context.pair_id);
      response = await new AddCodeReadMailbox(this.store).notice(inner, session, list, recheck); this.forwardPair(inner as unknown as PairFrame);
    } else response = await new AddCodeReadMailbox(this.store).member(inner, session, list, recheck, ip, true, group.route.group_id, recovery, false, true);
    recheck(); return { type: "add_auto_legacy_recovered", group_id: frame.group_id, response };
  }
  wakeAddAutoWork(): void {
    for (const socket of this.host.sockets()) {
      const a = socket.deserializeAttachment() as Attachment;
      if (!a?.autoWork || a.autoWakePending || !a.session || a.live || socket.readyState !== WebSocket.OPEN) continue;
      try {
        const s = this.box.session(a.session); requireThat(s.connection === a.connection && s.endpoint === this.box.currentList()?.body.connector.id, "unauthenticated", 401);
        a.autoWakePending = true; socket.serializeAttachment(a); socket.send(canonical({ type: "add_auto_work_available", request_id: a.autoWork }));
      } catch (error) { console.log(JSON.stringify({ code: "add_auto.publish.degraded", errorType: "MailboxError", errorCode: "delivery_unknown" })); }
    }
  }
  private forwardAutoNotice(frame: Record<string, unknown>): void {
    const e = frame.envelope as Envelope, target = e.header.recipients[0]!;
    const g = new AddAutoBinding(this.store).group(frame.group_id);
    for (const socket of this.host.sockets()) {
      const a = socket.deserializeAttachment() as Attachment;
      try {
        if (a?.pair && [g.route.r6.pair_id, g.route.r7.pair_id].includes(a.pair.id) && a.pair.endpoint === target.id) socket.send(canonical(frame));
        else if (a?.session && !a.live) {
          const session = this.box.session(a.session), current = this.box.currentList()?.body.devices.find(d => d.id === session.endpoint);
          if (session.endpoint === target.id && current?.key_id === target.key_id) socket.send(canonical(frame));
        }
      } catch (error) { console.log(JSON.stringify({ code: "add_auto.notice.degraded", errorType: "MailboxError", errorCode: "delivery_unknown" })); }
    }
  }
  private replayAutoNotices(socket: WebSocket, device: Device, pair?: string): void {
    const a = socket.deserializeAttachment() as Attachment;
    if (a.autoNoticeDone || a.live || !hasGroups(this.store)) return;
    // Member readers opt into unsolicited delivery with their first fetch.
    // Never interleave notices with authentication or signed-list catch-up.
    let count = 0; const start = performance.now();
    console.log(JSON.stringify({ code: "add_auto.notice.started", phase: "catch_up" }));
    try {
      for (const row of new AddAutoBinding(this.store).notices(device, a.autoNoticeAfter, pair)) {
        // Member catch-up yields between batches. A Pair is one group with at
        // most 64 notices and has no ordinary fetch loop to resume a batch.
        if (count >= (pair ? 64 : 8)) return;
        socket.send(canonical(row.frame)); count++;
        a.autoNoticeAfter = row.key; socket.serializeAttachment(a);
      }
      a.autoNoticeDone = true; socket.serializeAttachment(a);
    } catch (error) {
      // A successful fetch must not be followed by a spurious RPC error. Leave
      // the replay cursor for another fetch/reconnect; storage is never ACKed
      // as app consumption, and reconnect always replays the immutable bytes.
      console.log(JSON.stringify({ code: "add_auto.notice.degraded", phase: "catch_up", count, duration: performance.now() - start, errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: error instanceof MailboxError ? error.code : "delivery_unknown" }));
      return;
    } finally {
      console.log(JSON.stringify({ code: "add_auto.notice.progress", phase: "catch_up", count, duration: performance.now() - start }));
    }
    console.log(JSON.stringify({ code: "add_auto.notice.ok", phase: "catch_up", count, duration: performance.now() - start }));
  }
  private async autoReadFetch(request: Request, url: URL): Promise<Response> {
    return autoObserved("read", Date.now, async () => {
      requireThat(["/e2e/v7/add-auto/status", "/e2e/v7/add-auto/evidence"].includes(url.pathname), "not_found", 404);
      requireThat([...url.searchParams.keys()].join(",") === "binding" && url.searchParams.getAll("binding").length === 1);
      const binding = url.searchParams.get("binding")!; gateway(binding); new AddAutoBinding(this.store).available();
      const ip = await this.requestAddress(request);
      requireThat(request.method === "POST" && ["/e2e/v7/add-auto/status", "/e2e/v7/add-auto/evidence"].includes(url.pathname));
      const value = decode(await boundedBody(request, 2048));
      const response = await this.autoReadRequest(value, binding, url.origin, ip, undefined, request.signal); await this.schedule(); return new Response(canonical(response), { headers: { "cache-control": "no-store", "content-type": "application/json" } });
    });
  }
  private async autoReadRequest(value: unknown, binding: string, origin: string, ip: AddressIds, session?: Session, signal?: AbortSignal): Promise<unknown> {
    const reads = new AddAutoBinding(this.store);
    if (session) reads.work({ binding, endpoint: session.endpoint, connector: false, admin: false, ip }, true);
    const admitted = await this.env.GATEWAY_RELAY.getByName(addCodeObjectName(origin)).addAutoReadAdmission(origin, ip); if (!admitted.ok) throw new MailboxError(admitted.code, admitted.status);
    const current = session ? () => { const s = this.box.session(session.id); const device = this.box.currentList()?.body.devices.find(d => d.id === s.endpoint); requireThat(device, "unavailable", 404); return { device, head: s.listHash }; } : undefined;
    const response = await reads.request(value, binding, ip, current, () => this.wakeAddAutoWork());
    exact(value, ["type", "request", "wait_ms"]); uint(value.wait_ms);
    if ((response as { type: string }).type === "add_auto_evidence_result" || value.wait_ms === 0) return response;
    const req = value.request as { body: { request_id: string } }, id = req.body.request_id;
    const active = this.autoHttp.size; requireAddCodeQuota(active < 16, "read_socket_capacity", true);
    const job = this.store.get<AutoReadJob>(`adc7-bind:job:${id}`)!; const deadline = Math.min(Date.now() + value.wait_ms, job.expires);
    requireThat(![...this.autoHttp].some(w => w.id === id), "request_in_flight", 409);
    return new Promise(resolve => {
      let settled = false;
      const waiter = { id, deadline, finish: (result: unknown) => {
        if (settled) return;
        settled = true; this.autoHttp.delete(waiter); clearTimeout(timer); signal?.removeEventListener("abort", aborted); resolve(result);
      } };
      const aborted = () => {
        console.log(JSON.stringify({ code: "add_auto.read.cancelled", errorType: "Abort", errorCode: "delivery_unknown" }));
        waiter.finish({ type: "add_auto_read_pending", request_id: id });
      };
      const timer = setTimeout(() => { console.log(JSON.stringify({ code: "add_auto.read.timedOut", errorType: "Timeout", errorCode: "delivery_unknown" })); waiter.finish({ type: "add_auto_read_pending", request_id: id }); }, Math.max(0, deadline - Date.now()));
      this.autoHttp.add(waiter); signal?.addEventListener("abort", aborted, { once: true }); if (signal?.aborted) aborted(); this.deliverAutoReads();
    });
  }
  private deliverAutoReads(): void {
    const result = (id: string, deadline: number): unknown | undefined => {
      const unavailable = (error?: unknown) => {
        console.log(JSON.stringify({ code: "add_auto.read.blocked", errorType: error === undefined || error instanceof MailboxError ? "MailboxError" : "Error", errorCode: "unavailable" }));
        return { type: "error", code: "unavailable" };
      };
      try {
        new AddAutoBinding(this.store).available();
        if (deadline <= Date.now()) {
          console.log(JSON.stringify({ code: "add_auto.read.timedOut", errorType: "Timeout", errorCode: "delivery_unknown" }));
          return { type: "add_auto_read_pending", request_id: id };
        }
        const job = this.store.get<AutoReadJob>(`adc7-bind:job:${id}`);
        if (!job || job.retired || Date.now() >= job.expires) return unavailable();
        if (job.admission === "member") {
          const list = this.box.currentList(), device = list?.body.devices.find(d => d.id === job.endpoint);
          const head = registry(this.store).hash;
          if (!device || device.enc_key !== job.currentKey || head !== job.head) return unavailable();
        }
        return job.response;
      } catch (error) { return unavailable(error); }
    };
    for (const waiter of this.autoHttp) { const response = result(waiter.id, waiter.deadline); if (response !== undefined) waiter.finish(response); }
  }
  private forwardPair(frame: Omit<PairFrame, "type"> & { type: "pair" | "add_code_notice" }): void {
    const recipient = frame.envelope.header.recipients[0]!.id;
    for (const peer of this.host.sockets()) {
      try {
        if (peer.readyState !== WebSocket.OPEN) continue;
        const a = peer.deserializeAttachment() as Attachment;
        if (a?.pair) {
          if (a.pair.id === frame.pair_id && a.pair.binding === frame.envelope.header.binding && a.pair.endpoint === recipient) peer.send(canonical(frame));
        } else if (a?.session && !a.live) {
          const session = this.box.session(a.session);
          if (session.endpoint === recipient) {
            if (frame.type === "add_code_notice" && !a.codeNoticeReady) {
              cloudLog("mailbox_pair", "blocked", { errorType: "MailboxError", errorCode: "notice_recipient_not_ready" });
              continue;
            }
            const head = this.box.currentList()?.body;
            const member = head?.connector.id === recipient ? head.connector : head?.devices.find(d => d.id === recipient);
            if (member?.key_id !== frame.envelope.header.recipients[0]!.key_id) {
              // Historical evidence stays readable independently; a newly
              // rotated socket must not receive ciphertext for its retired key.
              cloudLog("mailbox_pair", "blocked", { errorType: "MailboxError", errorCode: frame.type === "add_code_notice" ? "notice_recipient_key_changed" : "pair_recipient_key_changed" });
              continue;
            }
          }
          if (session.endpoint === recipient && session.connection === a.connection) peer.send(canonical(frame));
        }
      } catch (error) { cloudLog("mailbox_pair", "failed", { errorType: "MailboxError", errorCode: code(error) }); }
    }
    console.log(JSON.stringify({ code: "mailbox_pair_forwarded" }));
  }
  private wakeConnectors(sender: string, recipients: string[]): void {
    let sent = 0;
    for (const peer of this.host.sockets()) {
      try {
        if (peer.readyState !== WebSocket.OPEN) continue;
        const a = peer.deserializeAttachment() as Attachment;
        if (!a?.wake || a.live || !a.session || this.live.has(a.connection)) continue;
        const session = this.box.session(a.session), connector = this.box.currentList()?.body.connector.id;
        requireThat(session.connection === a.connection && session.origin === a.origin, "unauthenticated", 401);
        if (session.endpoint !== connector || !recipients.includes(session.endpoint)) continue;
        peer.send(canonical({ extension: "mailbox_wake_v1", sender, type: "wake" })); sent++;
      } catch (error) {
        // Publication has already committed and its stored receipt was sent.
        console.log(JSON.stringify({ code: "mailbox_wake_send_failed", errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: error instanceof MailboxError ? code(error) : "wake_send_failed" }));
      }
    }
    if (sent) console.log(JSON.stringify({ code: "mailbox_wake_sent", count: sent }));
  }
  /** Best-effort wake only. Durable queues, initial drain and reconnect replay
   * remain authoritative; no packet or profile metadata enters the hint. */
  wakeAddCodeWork(): void {
    let count = 0;
    for (const socket of this.host.sockets()) {
      const a = socket.deserializeAttachment() as Attachment;
      if (!a?.codeWork || !a.session || a.live || socket.readyState !== WebSocket.OPEN) continue;
      try {
        const session = this.box.session(a.session);
        requireThat(session.connection === a.connection && session.endpoint === this.box.currentList()?.body.connector.id, "unauthenticated", 401);
        socket.send(canonical({ type: "add_code_work_available", request_id: a.codeWork })); count++;
      } catch (error) {
        console.log(JSON.stringify({ code: "add_code.work.degraded", errorType: "MailboxError", errorCode: code(error) }));
      }
    }
    if (count) console.log(JSON.stringify({ code: "add_code.work.sent", count }));
  }
  private async cloudWrite<T>(extra: number, work: () => Promise<T>): Promise<T> {
    const budget = this.host.budget?.();
    return budget ? await budget.run(extra, work) : await work();
  }
  close(socket: WebSocket): void {
    const attachment = socket.deserializeAttachment() as Attachment;
    if (this.retireLegacyReadSocket(socket)) return;
    const control = new AddAutoControl(this.store), current = control.current();
    if (!this.store.get("deleted") && attachment?.autoLease?.mode === "creation" && current?.generation === attachment.autoLease.generation && current.connection === attachment.connection) {
      control.restrict(attachment.autoLease);
      console.log(JSON.stringify({ code: "add_auto.negotiate.degraded", phase: "recovery", errorType: "Disconnect", errorCode: "delivery_unknown" }));
    }
    if (attachment?.connection) this.live.close(attachment.connection);
    if (attachment?.session) this.box.close(attachment.session);
    if (attachment?.challenge) this.store.delete(`challenge:${attachment.challenge.nonce}`);
  }
  async flushAutoControl(): Promise<void> {
    const control = new AddAutoControl(this.store); let lease = control.current();
    if (!lease || this.store.get("deleted")) return;
    if (lease.mode === "creation" && (!autoEnabled(this.env) || !addCodeEnabled(this.env))) lease = control.restrict(lease);
    try {
      await control.propagate(lease, async (origin, captured) => {
        const key = `add-code-origin:${await digest(utf8(origin))}`;
        control.check(captured);
        const association = this.store.get<{ binding: string }>(key);
        requireThat(association, "unavailable", 404);
        const result = await this.env.GATEWAY_RELAY.getByName(addCodeObjectName(origin)).addAutoControl(origin, association.binding, captured);
        control.check(captured); if (!result.ok) throw new MailboxError(result.code, result.status);
      });
    } catch (error) {
      console.log(JSON.stringify({ code: "add_auto.negotiate.degraded", errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: error instanceof MailboxError ? error.code : "temporarily_unavailable" }));
      await this.host.alarm(Date.now() + 60000);
    }
  }
  /** Deploy compatibility only: these hibernated transports no longer exist.
   * Check the old discriminants before any member/pair attachment handling. */
  private retireLegacyReadSocket(socket: WebSocket): boolean {
    const attachment = socket.deserializeAttachment();
    if (!attachment || typeof attachment !== "object" || !("read" in attachment || "autoRead" in attachment)) return false;
    if (this.retiredReadSockets.has(socket)) return true;
    // Retire before close: a host exception cannot restore admission capacity
    // or repeat the same failed close during a later callback.
    this.retiredReadSockets.add(socket);
    if (socket.readyState === WebSocket.OPEN) {
      try { socket.close(1000, "transport_removed"); }
      catch {
        console.log(JSON.stringify({ code: "mailbox.read.retire_failed", reason: "transport_removed", errorType: "Error", errorCode: "socket_close_failed" }));
      }
    }
    return true;
  }
  private invalidateSockets(): void {
    for (const socket of this.host.sockets()) {
      if (this.retireLegacyReadSocket(socket)) continue;
      const attachment = socket.deserializeAttachment() as Attachment;
      try {
        if (attachment.deletionSession && this.store.get("deleted")) {
          requireThat(attachment.deletionSession.expires > Date.now() && this.host.deletionReceipt?.()?.endpoint === attachment.deletionSession.endpoint, "unauthenticated", 401);
        } else if (attachment.pair) {
          new PairingMailbox(this.store).route(attachment.pair.id, attachment.pair.binding);
        } else if (attachment.session) this.box.session(attachment.session, false);
        else requireThat(attachment.challenge?.expires > Date.now(), "unauthenticated", 401);
      } catch (error) {
        if (attachment?.pair) cloudLog("mailbox_pair_socket", "blocked", { errorType: "MailboxError", errorCode: code(error) });
        socket.close(4401, "unauthenticated"); this.close(socket);
      }
    }
  }
  async alarm(): Promise<void> {
    await this.flushAutoControl();
    this.box.sweep(); this.invalidateSockets(); this.deliverAutoReads();
    const mode = operationDeploymentMode(this.env);
    if (mode !== "serving") cloudLog("mailbox_wake", "deferred", { mode, count: this.box.dueWakes().length });
    for (const row of operationDeploymentMode(this.env) === "serving" ? this.box.dueWakes() : []) {
      const provider = this.box.pushTarget(row.payload.device)?.provider;
      if (!provider) {
        cloudLog("mailbox_wake", "degraded", { errorType: "PushTargetError", errorCode: "push_target_missing" });
        this.box.settleWake(row.key, row.job, true); continue;
      }
      const floorKey = `push-backoff:${provider ?? "none"}`;
      const floor = this.store.get<number>(floorKey) ?? 0;
      if (floor > Date.now()) { this.box.settleWake(row.key, row.job, false, floor); continue; }
      let result: boolean | PushDeliveryResult;
      const started = Date.now();
      cloudLog("mailbox_wake", "started");
      try { result = await this.host.sendWake(row.job); }
      catch (error) { cloudLog("push", "failed", { errorType: "PushError", errorCode: "mailbox_push_failed" }); result = { outcome: "transient" }; }
      const delivered = result === true || typeof result === "object" && result.outcome === "success";
      cloudLog("mailbox_wake", delivered ? "ok" : "degraded", {
        elapsedMs: Date.now() - started,
        ...(!delivered ? { errorType: "PushDeliveryError", errorCode: "mailbox_wake_pending" } : {}),
      });
      if (typeof result === "boolean") this.box.settleWake(row.key, row.job, result);
      else {
        const notBefore = result.outcome === "configuration" ? Date.now() + 900000 :
          result.outcome === "transient" ? (result.providerNotBefore ?? 0) : 0;
        if (result.outcome === "transient" && result.scope === "provider") this.store.put(floorKey, Math.max(notBefore, Date.now() + (result.floor === "quota" ? 60000 : 1000)), row.job.expires);
        this.box.settleWake(row.key, row.job, result.outcome === "success" || result.outcome === "permanent_invalid_target", notBefore, result.outcome === "transient" && result.floor === "quota");
      }
    }
    await this.schedule();
  }
  private async schedule(): Promise<void> {
    // Successful reads also repair old mailboxes, after sending their reply.
    // Persisted progress and the alarm survive hibernation/DO eviction.
    this.box.reclaimRemovedDeliveries();
    this.box.reclaimOldFiles();
    const times = [this.box.nextAlarm(operationDeploymentMode(this.env) === "serving"), new AddAutoControl(this.store).current()?.pending.length ? Date.now() + 60000 : null].filter((n): n is number => n !== null);
    const at = times.length ? Math.min(...times) : null;
    // A pre-sweep idle check or allocation retirement may have armed cleanup
    // during this callback. Settle that alarm even when the sweep drained it.
    await this.host.alarm(at);
    if (at === null) {
      console.log(JSON.stringify({ code: "mailbox_alarm_ok", state: "idle" }));
    }
  }
}
function code(error: unknown): string { return error instanceof CloudPlanError || error instanceof MailboxError ? error.code : "invalid_envelope"; }
