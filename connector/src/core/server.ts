// SPDX-License-Identifier: MIT
import { reconcileHermesHomeTarget } from './hermes-home-target';
import { resolveHermesBinary } from "./hermes-binary";
import { VERSION } from "../version";
import { monotonicClock } from "../shared/clock";
import { startBindingPhoneMcp } from "../mcp";
import { OpenClawBindings } from "./engines";
import type { ServerWebSocket } from "bun";
import type { ConnectorConfig, RunningConnector } from "./api";
import type { CoreOptions } from "./index";
import { DeliveryStore } from "./store";
import { CoreError, record, requireValue } from "../shared/errors";
import { devToken, loopback, readUpgradeToken, verifyUpgradeToken } from "../shared/security";
import { descriptorFrame, jsonLine } from "../shared/wire";
import { parseHermesRelaySessionRoute } from "../../../relay/src/hermes-channel-routing";
import { MAX_ENROLLMENT_BODY_BYTES } from "../../../relay/src/limits";
import type { AppTransport, OutboundDelivery } from "./app-transport";
import { LoopbackDevTransport } from "./dev-transport";
import { Application } from "./application";
import { HermesActions, offerInOneCommit } from "./hermes-actions";
import { HermesApprovals } from "./hermes-approvals";
import { HermesTitleSync } from "./hermes-title-sync";
import { MediaService } from "./media";
import { HostedE2ERuntime } from "../e2e/hosted-runtime";
import { E2ERuntime } from "../e2e/runtime";
import { OUTBOUND_REPLAY_INTERVAL_MS, pendingOutbound } from "./outbound-replay";
interface SocketData {
  bindingId: string;
  socketId: string;
  ready: boolean;
  idle: boolean;
  active: string | null;
  chain: Promise<void>;
  /** Bytes of received frames still waiting on `chain`. */
  queuedBytes: number;
  lastSend: number;
  cancellation: AbortController;
}
/** One stock frame. `json.dumps` escapes every non-ASCII UTF-16 unit to six
 * bytes, so a 64 KiB limit dropped non-Latin answers of about 10,900 units;
 * 1 MiB fits every answer up to the 120,000-unit content cap (long-text.ts).
 * Only an authenticated binding peer can send on this socket. */
const HERMES_FRAME_BYTES = 1024 * 1024;
/** Frames run one at a time. A peer that outpaces them is closed (1008)
 * before its backlog exceeds this many bytes. */
const HERMES_QUEUED_BYTES = 4 * 1024 * 1024;
/** WS frame map: contract §1/§3/§3.2/§4/§5 and ws_transport.py
 * gateway/relay/ws_transport.py: connect, _request_response, _send_inbound_ack, go_idle, send_interrupt.
 * Outbound results always follow SQL commit. One ack-gated inbound at a time.
 */
export async function startServer(config: ConnectorConfig, store: DeliveryStore, options: CoreOptions = {}): Promise<RunningConnector> {
  const now = () => monotonicClock.now(), startedAt = now(), sockets = new Map<string, ServerWebSocket<SocketData>>();
  const cleanup: (() => void | Promise<void>)[] = [];
  const frameTasks = new Set<Promise<void>>(), cancellation = new AbortController();
  let stopped = false;
  try {
    const transport: AppTransport = options.transport ? await options.transport(store) : config.devPlaintext ? new LoopbackDevTransport(devToken(config.dataDir)) : config.e2e?.hosted ? await HostedE2ERuntime.start(config, store) : await E2ERuntime.start(config, store);
    cleanup.push(() => transport.close());
    store.log(config.autoUpdate === false ? "auto_update_disabled" : "auto_update_enabled");
    const media = new MediaService(store), hermes = new HermesActions(store, media, transport);
    const titleSync = config.devPlaintext ? undefined : new HermesTitleSync(store, transport, config.hermes, options.titleSync);
    cleanup.push(() => titleSync?.close());
    const binaryRejections = new Set<string>();
    const hermesBinary = () => resolveHermesBinary({ log: code => {
      if (!binaryRejections.has(code)) { binaryRejections.add(code); store.log(code); }
    } });
    const homeTasks = new Set<Promise<void>>();
    const reconcileHome = async (id: string) => {
      if (config.devPlaintext || store.db.query("SELECT 1 FROM binding_engines WHERE binding_id=?").get(id)) return;
      const binding = store.binding(id);
      await (options.homeTarget ?? reconcileHermesHomeTarget)(hermesBinary(), binding.profile, binding.root_id, code => store.log(code), { home: config.hermes ?? {} });
    };
    for (const binding of store.bindings()) if (binding.kind !== 'openclaw' && store.binding(binding.id).secret) await reconcileHome(binding.id);
    const wakeCooldown = new Map<string, number>(), wakeTasks = new Set<Promise<void>>();
    const dispatchTasks = new Map<string, Promise<void>>();
    cleanup.push(async () => {
      await Promise.all(dispatchTasks.values()); await Promise.all(wakeTasks); await Promise.all(homeTasks);
    });
    function wake(id: string) {
      const binding = store.binding(id);
      if (!binding.wake_url || now() - (wakeCooldown.get(id) ?? -Infinity) < 30000)
        return;
      wakeCooldown.set(id, now());
      const task = fetch(binding.wake_url, { method: "GET", redirect: "error", signal: AbortSignal.timeout(2000) }).then(async (response) => {
        await response.body?.cancel();
        store.log(response.ok ? "wake_sent" : "wake_refused");
      }).catch(error => {
        store.log(error instanceof Error && error.name === "TimeoutError" ? "wake_timed_out" : "wake_failed");
      });
      wakeTasks.add(task);
      void task.finally(() => wakeTasks.delete(task));
    }
    function dispatch(id: string) {
      if (dispatchTasks.has(id)) return;
      const task = dispatchOne(id).catch(error => { store.log("dispatch_blocked"); }).finally(() => dispatchTasks.delete(id));
      dispatchTasks.set(id, task);
    }
    async function dispatchOne(id: string) {
      if (stopped)
        return;
      if (engines.has(id)) {
        if (engines.state(id) !== "connected") return;
        for (;;) {
          const queued = store.firstQueued(id);
          if (stopped || !queued) return;
          await engines.dispatchQueued(application, id, queued);
        }
      }
      while (store.firstQueued(id)?.frame && ["hermes_native_approval", "hermes_native_clarify"].includes(JSON.parse(store.firstQueued(id)!.frame).type)) {
        await (JSON.parse(store.firstQueued(id)!.frame).type === "hermes_native_clarify" ? clarify : approvals).dispatch(application, id, store.firstQueued(id)!);
        if (stopped) return;
      }
      const socket = sockets.get(id);
      if (!socket?.data.ready || socket.data.idle) {
        if (store.firstQueued(id))
          wake(id);
        return;
      }
      if (socket.data.active !== null) {
        if (store.db.query("SELECT 1 FROM queue WHERE binding_id=? AND buffer_id=?").get(id, socket.data.active))
          return;
        socket.data.active = null;
      }
      const row = store.firstQueued(id);
      if (!row)
        return;
      socket.data.active = row.buffer_id;
      socket.data.lastSend = now();
      const frame = JSON.parse(row.frame);
      if (frame.event?.prompt_response) {
        const response = frame.event.prompt_response;
        const target = store.message(id, response.prompt_message_id, row.conversation_id);
        if (target.metadata.contentKind !== "prompt" || target.metadata.prompt.kind !== "clarify") {
          // Upgrades may leave a previously queued raw stock approval. Retiring
          // it here prevents replay from reaching Hermes' session FIFO resolver.
          store.log("hermes_approval_stock_answer_blocked");
          store.acknowledgeInbound(id, row.buffer_id);
          socket.data.active = null;
          return;
        }
      }
      if (frame.event.media_urls) {
        frame.event.media_urls = frame.event.media_urls.map((url: string) => media.stockUrl(new URL(url).pathname.split("/").at(-1)!));
        for (const item of frame.event.media ?? [])
          item.url = media.stockUrl(new URL(item.url).pathname.split("/").at(-1)!);
      }
      const send = () => {
        requireValue(!stopped && sockets.get(id) === socket && socket.data.ready && !socket.data.idle, "dispatch_outcome_unknown", 409);
        // Secure dispatch can yield; resolve the title only at the actual send.
        frame.event.source.chat_topic = frame.event.source.thread_id === null
          ? null : store.conversation(id, row.conversation_id).title || null;
        socket.data.lastSend = now();
        socket.send(jsonLine(frame));
      };
      try {
        if (transport.dispatchSecure) {
          if (!await transport.dispatchSecure(id, row.buffer_id, send)) { socket.data.active = null; queueMicrotask(() => dispatch(id)); }
        } else send();
      } catch (error) { socket.data.active = null; throw error; }
    }
    function offer(delivery: OutboundDelivery) {
      try {
        transport.publish(delivery);
      }
      catch (error) {
        store.log("transport_publish_failed");
      }
    }
    const application = new Application(store, transport, media, dispatch, { ...options,
      beforeHermesRename: (id, conversationId) => titleSync?.beforeRename(id, conversationId),
    });
    const approvals = new HermesApprovals(store, transport, hermes, offer, config.hermes);
    const clarify = new HermesApprovals(store, transport, hermes, offer, config.hermes, undefined, "clarify");
    cleanup.push(() => approvals.close(), () => clarify.close());
    application.hermesApprovals = approvals;
    application.hermesClarify = clarify;
    transport.attach(application);
    // No socket survives a process restart. Finish its saved streams before replay.
    for (const binding of store.bindings()) hermes.interrupt(binding.id);
    function authenticate(request: Request): string {
      const token = readUpgradeToken(request.headers.get("authorization"));
      requireValue(token, "unauthenticated", 401);
      const binding = store.binding(token.gatewayId);
      requireValue(binding.secret && verifyUpgradeToken(token, binding.secret), "unauthenticated", 401);
      requireValue(!store.db.query("SELECT 1 FROM binding_engines WHERE binding_id=?").get(binding.id), "wrong_binding_kind", 403);
      return binding.id;
    }
    const server = Bun.serve<SocketData>({
      hostname: config.listen.host, port: config.listen.port, maxRequestBodySize: 26 * 1024 * 1024,
      async fetch(request, server) {
        try {
          requireValue(!stopped, "connector_stopping", 503);
          const url = new URL(request.url);
          if (url.pathname.startsWith("/relay/idp/")) {
            requireValue(request.method === "GET", "method_not_allowed", 405);
            requireValue(!request.headers.has("origin") && request.headers.get("host") === new URL(listenUrl).host, "browser_origin_denied", 403);
            const match = /^\/relay\/idp\/(gw-[A-Za-z0-9._-]+)\/([A-Za-z0-9_-]{43})$/.exec(url.pathname);
            requireValue(match && !url.search, "enrollment_invalid", 403);
            return Response.json({ access_token: store.enrollmentIdentity(match[1]!, match[2]!) }, { headers: { "cache-control": "no-store", "referrer-policy": "no-referrer" } });
          }
          if (url.pathname === "/relay/enroll") {
            requireValue(request.method === "POST", "method_not_allowed", 405);
            const body = await readObject(request, MAX_ENROLLMENT_BODY_BYTES);
            requireValue(Object.keys(body).length === 2 && typeof body.enrollmentToken === "string" && typeof body.gatewayId === "string", "invalid_request", 400);
            const result = store.redeem(body.enrollmentToken, body.gatewayId, request.headers.get("authorization")?.replace(/^Bearer /, ""));
            // Enrollment's stock launcher may hold its runtime lock until this
            // response returns. Do not wait on a second stock process here.
            const task = reconcileHome(body.gatewayId);
            homeTasks.add(task);
            void task.finally(() => homeTasks.delete(task));
            return Response.json(result, { headers: { "cache-control": "no-store" } });
          }
          if (url.pathname === "/relay/provision") {
            // Local credentials only; no Portal/NAS trust or remote wake targets.
            const id = authenticate(request);
            requireValue(request.method === "POST", "method_not_allowed", 405);
            const body = await readObject(request, MAX_ENROLLMENT_BODY_BYTES);
            requireValue(typeof body.wakeUrl === "string", "invalid_wake_url");
            const target = new URL(body.wakeUrl);
            requireValue(target.protocol === "http:" && loopback(target.hostname.replace(/^\[|\]$/g, "")) && !target.username && !target.password, "loopback_required");
            store.db.query("UPDATE bindings SET wake_url=? WHERE id=?").run(target.href, id);
            return Response.json({ success: true });
          }
          if (url.pathname === "/relay") {
            const id = authenticate(request);
            requireValue(request.headers.get("upgrade")?.toLowerCase() === "websocket", "websocket_required", 426);
            if (server.upgrade(request, {
              data: {
                bindingId: id, socketId: crypto.randomUUID(), ready: false, idle: false, active: null, chain: Promise.resolve(), queuedBytes: 0, lastSend: 0, cancellation: new AbortController()
              }
            }))
              return;
            throw new CoreError("websocket_required", 426);
          }
          if (url.pathname === "/relay/media" || url.pathname.startsWith("/relay/media/")) {
            const id = authenticate(request);
            if (url.pathname === "/relay/media") {
              requireValue(request.method === "POST", "method_not_allowed", 405);
              return await media.uploadStock(id, request);
            }
            requireValue(request.method === "GET", "method_not_allowed", 405);
            return media.downloadStock(id, url.pathname.slice("/relay/media/".length));
          }
          const app = await transport.fetch?.(request);
          if (app)
            return app;
          return Response.json({ error: "not_found" }, { status: 404 });
        }
        catch (error) {
          const known = error instanceof CoreError;
          store.log(known ? "request_rejected" : "request_failed");
          return Response.json({ error: known ? error.code : "internal_error" }, { status: known ? error.status : 500 });
        }
      },
      websocket: {
        maxPayloadLength: HERMES_FRAME_BYTES,
        message(socket, message) {
          if (stopped) return;
          const bytes = typeof message === "string" ? Buffer.byteLength(message) : message.byteLength;
          if (socket.data.queuedBytes + bytes > HERMES_QUEUED_BYTES) {
            store.log("hermes_socket_queue_overflow");
            socket.close(1008, "queue_overflow");
            return;
          }
          socket.data.queuedBytes += bytes;
          // Serialize frames even when a post-commit hook yields. Never ACK a
          // later frame while its predecessor still has an unknown outcome.
          socket.data.chain = socket.data.chain.then(async () => {
            for (const line of String(message).split("\n").filter(Boolean)) {
              if (stopped) { store.log("hermes_frame_cancelled"); return; }
              const frame: unknown = JSON.parse(line);
              requireValue(record(frame), "invalid_frame");
              const id = socket.data.bindingId;
              store.binding(id);
              if (frame.type === "hello") {
                requireValue(frame.platform === "relay" && typeof frame.botId === "string", "invalid_hello");
                const previous = sockets.get(id);
                if (previous && previous !== socket) {
                  previous.data.ready = false;
                  previous.close(4000, "connection_replaced");
                }
                // Also recover a close whose commit failed (for example, disk full).
                if (previous !== socket) for (const delivery of hermes.interrupt(id)) offer(delivery);
                sockets.set(id, socket);
                socket.data.ready = true;
                socket.data.idle = false;
                socket.data.active = null;
                socket.send(jsonLine(descriptorFrame));
                store.db.query("UPDATE bindings SET last_seen=?,idle=0 WHERE id=?").run(new Date().toISOString(), id);
                store.log("hermes_connected");
                transport.hermesConnection?.(id, true);
                dispatch(id);
                continue;
              }
              requireValue(socket.data.ready && sockets.get(id) === socket, "hello_required");
              if (frame.type === "inbound_ack") {
                requireValue(typeof frame.bufferId === "string", "invalid_ack");
                // A stale/replayed ACK cannot remove a different active delivery.
                if (frame.bufferId === socket.data.active) {
                  if (transport.acknowledgeSecure) await transport.acknowledgeSecure(id, frame.bufferId);
                  else store.acknowledgeInbound(id, frame.bufferId);
                  socket.data.active = null;
                  dispatch(id);
                }
                continue;
              }
              if (frame.type === "going_idle") {
                socket.data.idle = true;
                store.db.query("UPDATE bindings SET idle=1 WHERE id=?").run(id);
                socket.send(jsonLine({ type: "going_idle_ack" }));
                continue;
              }
              if (frame.type === "interrupt") {
                const route = parseHermesRelaySessionRoute(frame.session_key);
                requireValue(route, "invalid_session");
                store.route(id, route.chatId, route.threadId);
                requireValue(route.ownerId === null || route.ownerId === store.binding(id).owner_id, "owner_mismatch", 403);
                socket.send(jsonLine({ type: "interrupt_inbound", session_key: frame.session_key, chat_id: route.chatId }));
                continue;
              }
              requireValue(frame.type === "outbound" && typeof frame.requestId === "string" && frame.requestId.length > 0 && frame.requestId.length <= 200 && record(frame.action), "invalid_frame");
              try {
                if (frame.action.op === "prompt" && ["approval", "clarify"].includes(frame.action.prompt_kind as string)) {
                  const result = await (frame.action.prompt_kind === "clarify" ? clarify : approvals).stock(id, frame.requestId, frame.action);
                  socket.send(jsonLine({ type: "outbound_result", requestId: frame.requestId, result }));
                  continue;
                }
                const preparedMediaId = await hermes.prepareMedia(id, frame.requestId, frame.action, () => {
                  requireValue(!stopped && sockets.get(id) === socket && socket.data.ready, "connection_changed", 409);
                }, AbortSignal.any([cancellation.signal, socket.data.cancellation.signal]));
                requireValue(!stopped && sockets.get(id) === socket && socket.data.ready, "connection_changed", 409);
                const result = hermes.handle(id, frame.requestId, frame.action, preparedMediaId, socket.data.socketId);
                await options.afterCommit?.("hermes");
                if (socket.data.ready)
                  offerInOneCommit(store, offer, result.deliveries);
                if (result.delivery && ["send", "follow_up", "edit", "send_media"].includes(String(frame.action.op)) &&
                  (!record(frame.action.metadata) || frame.action.metadata.streaming !== true))
                  titleSync?.afterReply(result.delivery);
                socket.send(jsonLine({ type: "outbound_result", requestId: frame.requestId, result: result.result }));
              }
              catch (error) {
                if (!(error instanceof CoreError))
                  throw error;
                store.log(stopped || socket.data.cancellation.signal.aborted ? "hermes_action_cancelled" : "hermes_action_rejected");
                socket.send(jsonLine({ type: "outbound_result", requestId: frame.requestId, result: { success: false, error: error.code } }));
              }
            }
          }).catch(error => {
            store.log("hermes_frame_rejected");
            socket.close(1008, "invalid_frame");
          }).finally(() => { socket.data.queuedBytes -= bytes; });
          const task = socket.data.chain;
          frameTasks.add(task);
          void task.then(() => frameTasks.delete(task));
        },
        close(socket, code, reason) {
          socket.data.cancellation.abort();
          socket.data.ready = false;
          if (stopped) return;
          if (sockets.get(socket.data.bindingId) === socket) { sockets.delete(socket.data.bindingId); transport.hermesConnection?.(socket.data.bindingId, false); }
          try {
            for (const delivery of hermes.interrupt(socket.data.bindingId, socket.data.socketId)) offer(delivery);
          } catch (error) { store.log("hermes_interrupt_failed"); }
          // Logged after the socket's cleanup, so a failed ops-log write can
          // never leave a closed socket registered. The close code is the
          // count; uWS reports a frame over the limit as 1006 "Received too
          // big message", which never reaches `message`. A peer chooses its
          // own close reason but can never send 1006 (RFC 6455 §7.4.1), so
          // only the pair of both marks the limit.
          store.log(code === 1006 && /too big/i.test(reason) ? "hermes_socket_closed_oversize" : "hermes_socket_closed", code);
        },
      },
    });
    cleanup.push(async () => { await server.stop(true); await Promise.all(frameTasks); });
    const listenUrl = `http://${config.listen.host === "::1" ? "[::1]" : config.listen.host}:${server.port}`;
    const engines = new OpenClawBindings(store, media, transport);
    cleanup.push(() => engines.close());
    application.engines = engines;
    const phoneMcp = startBindingPhoneMcp(store, transport);
    cleanup.push(() => phoneMcp.stop());
    engines.sync();
    // Separate CLI processes can add/revoke bindings while serve stays running.
    const bindingTimer = setInterval(() => {
      try { phoneMcp.sync(); engines.sync(); }
      catch (error) { store.log("binding_sync_failed"); }
    }, 250);
    cleanup.push(() => clearInterval(bindingTimer));
    bindingTimer.unref();
    media.setOrigin(listenUrl);
    // Stock ACKs only after durable handoff. If a connected peer stalls, reconnect
    // forces an ordered replay; the original IDs remain unchanged.
    // Replay committed outbound payloads after the caller receives the listener.
    // ACK state lives in SQLite, never in a transport's memory.
    let replayTimer: ReturnType<typeof setTimeout> | undefined;
    let replayBinding = 0, replayCursor = 0;
    const replayBindings = store.bindings();
    function replay() {
      if (stopped)
        return;
      const binding = replayBindings[replayBinding];
      if (!binding) {
        replayTimer = undefined;
        return;
      }
      const rows = pendingOutbound(store, binding.id, replayCursor);
      for (const row of rows) {
        offer(JSON.parse(row.delivery));
        replayCursor = row.sequence;
      }
      if (rows.length < 100) {
        replayBinding++;
        replayCursor = 0;
      }
      replayTimer = setTimeout(replay, 0);
    }
    replayTimer = setTimeout(replay, 0);
    const outboundRetryTimer = setInterval(() => {
      if (replayTimer !== undefined)
        return;
      replayBinding = 0;
      replayCursor = 0;
      replayBindings.splice(0, replayBindings.length, ...store.bindings());
      replayTimer = setTimeout(replay, 0);
    }, OUTBOUND_REPLAY_INTERVAL_MS);
    cleanup.push(() => { clearInterval(outboundRetryTimer); clearTimeout(replayTimer); });
    outboundRetryTimer.unref();
    const retryTimer = setInterval(() => {
      for (const socket of sockets.values()) {
        if (socket.data.active && now() - socket.data.lastSend > 30000 && !socket.data.idle)
          socket.close(4001, "delivery_ack_timeout");
        else if (!socket.data.active) dispatch(socket.data.bindingId);
      }
      for (const binding of store.bindings()) {
        const queued = store.firstQueued(binding.id);
        // Native approval recovery uses its own control socket, including before
        // the stock relay reconnects after a connector restart.
        if (queued && (binding.kind === "openclaw" || ["hermes_native_approval", "hermes_native_clarify"].includes(JSON.parse(queued.frame).type))) dispatch(binding.id);
      }
    }, 5000);
    cleanup.push(() => clearInterval(retryTimer));
    retryTimer.unref();
    return {
      listenUrl,
      status() {
        // ACKs settle delivery, not generation. A persisted open stream remains
        // busy through tool calls and native approval/clarification pauses.
        const streaming = store.db.query<{ binding_id: string; id: string; json: string }, []>("SELECT binding_id,id,json FROM receipts WHERE scope='hermes_stream'").all()
          .some(row => store.receiptValue<{ state: string }>(row.binding_id, "hermes_stream", row.id, row.json).state === "open");
        return {
          updateBusy: streaming || engines.updateBusy() || dispatchTasks.size > 0 || [...sockets.values()].some(socket => socket.data.active !== null),
          hermesBinary: hermesBinary(), version: VERSION, uptimeMs: now() - startedAt, listenUrl, storage: { path: store.path, bytes: store.bytes() }, bindings: store.bindings().map(binding => ({
            id: binding.id, profile: binding.profile, kind: binding.kind, ...(binding.kind === "openclaw" ? { ...engines.localApprovalStatus(binding.id), openclawState: engines.state(binding.id) ?? "connecting", openclawAuthConfigured: !!(process.env.UNBOUND_OPENCLAW_TOKEN || process.env.UNBOUND_OPENCLAW_PASSWORD), openclawReachability: ["connected", "pairing_pending"].includes(engines.state(binding.id) ?? "") ? "reachable" as const : "unknown" as const } : {}), ...(phoneMcp.get(binding.id) ? { mcpUrl: phoneMcp.get(binding.id)!.url } : {}), hermesConnected: sockets.has(binding.id), lastSeenAt: store.binding(binding.id).last_seen, queuedToApp: store.queuedToApp(binding.id), queuedToHermes: store.count("queue", binding.id), conversations: store.count("conversations", binding.id)
            , ...(transport.pairingStatus ? { pairing: transport.pairingStatus(binding.id) } : {})
          }))
        };
      },
      async stop() {
        if (stopped)
          return;
        stopped = true;
        cancellation.abort();
        titleSync?.close();
        for (const [id, socket] of sockets) {
          socket.data.ready = false;
          transport.hermesConnection?.(id, false);
        }
        sockets.clear();
        await approvals.close(); await clarify.close();
        clearInterval(bindingTimer);
        clearInterval(retryTimer);
        clearInterval(outboundRetryTimer);
        clearTimeout(replayTimer);
        await server.stop(true);
        await Promise.all(frameTasks);
        for (const binding of store.bindings()) for (const delivery of hermes.interrupt(binding.id)) offer(delivery);
        await Promise.all(dispatchTasks.values());
        await Promise.all(wakeTasks);
        await Promise.all(homeTasks);
        await phoneMcp.stop();
        await engines.close();
        await transport.close();
        store.close();
      },
    };
  } catch (error) {
    stopped = true; cancellation.abort();
    const failures: unknown[] = [];
    // A failed diagnostic write must not strand the resources it describes.
    // Propagate logging failures with the original startup/cleanup failure.
    try { store.log("connector_start_failed"); }
    catch (logError) { failures.push(logError); }
    for (const close of cleanup.reverse()) {
      try { await close(); }
      catch (cleanupError) {
        failures.push(cleanupError);
        try { store.log("connector_start_cleanup_failed"); }
        catch (logError) { failures.push(logError); }
      }
    }
    if (failures.length) throw new AggregateError([error, ...failures], "connector_start_failed");
    throw error;
  }
}
async function readObject(request: Request, max: number): Promise<Record<string, unknown>> {
  requireValue(Number(request.headers.get("content-length") ?? 0) <= max, "payload_too_large", 413);
  const text = await request.text();
  requireValue(Buffer.byteLength(text) <= max, "payload_too_large", 413);
  let value: unknown;
  try {
    value = JSON.parse(text);
  }
  catch (error) {
    throw new CoreError("invalid_json", 400);
  }
  requireValue(record(value), "invalid_request", 400);
  return value;
}
