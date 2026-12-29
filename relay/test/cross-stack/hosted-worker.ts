// SPDX-License-Identifier: MIT
import { createRelayWorker, GatewayRelay, GatewayDirectory, AbuseGuard, RelayAccount } from "../../src/index";
import { canonical } from "../../src/mailbox/wire";
export { GatewayRelay, GatewayDirectory, AbuseGuard, RelayAccount };

const wakeDisabled = false;
// Only the snapshotted localhost fixture can emulate an older relay.
type Counts = Record<string, number>;
export function appCutEndpoints(rows: Record<string, { active: number; input: Counts }>, connector: string | null): string[] {
  return Object.entries(rows).filter(([id, row]) =>
    id !== connector && id !== "null" && (row.active > 0 || (row.input.auth ?? 0) > 0)).map(([id]) => id);
}
// refusals counts each non-101 member-mailbox upgrade reply by HTTP status;
// firstRefusalAt is the worker clock of the first one. Pair sockets and
// requests without an endpoint are never counted. Never a URL, message or body.
const endpoints: Record<string, { connects: number; active: number; input: Counts; output: Counts; errors: Counts; put: number; get: number; storedPublications: { epoch: number; seq: number }[]; publications: { seq: number; at: number }[]; refusals: Counts; firstRefusalAt: number | null }> = {};
let rejectEndpoint: string | undefined;
let injected = 0;
let cutEndpoint: string | undefined;
const cuts: Record<string, number> = {};
const cutRequests: Record<string, { generation: number; applied: boolean }> = {};
let latencyMs = 0;
let holdApproval = false;
const held: (() => void)[] = [];
// One-shot hold of the connector's epoch `register` frame. The connector's
// registration deadline (hosted-registration.ts, 15 s) starts when it sends
// that frame, so the auto-release counts from the frame's arrival and stays
// well under it. The harness releases earlier, from inside B's first chat.
// `epochs` keeps only each held list's public epoch number.
const REGISTER_HOLD_MS = 10000;
let holdRegister = false;
const heldRegister: (() => void)[] = [];
let registerTimer: ReturnType<typeof setTimeout> | undefined;
let registerHold = { heldFrames: 0, epochs: [] as number[], startedAt: 0, endedAt: 0, expired: false };
function releaseRegister(expired: boolean) {
  if (registerTimer !== undefined) clearTimeout(registerTimer);
  registerTimer = undefined;
  if (holdRegister && registerHold.startedAt) {
    registerHold.endedAt = Date.now();
    registerHold.expired = expired;
  }
  holdRegister = false;
  for (const send of heldRegister.splice(0)) send();
}
function metrics(endpoint: string) {
  return endpoints[endpoint] ??= { connects: 0, active: 0, input: {}, output: {}, errors: {}, put: 0, get: 0, storedPublications: [], publications: [], refusals: {}, firstRefusalAt: null };
}
function count(counts: Counts, key: string) { counts[key] = (counts[key] ?? 0) + 1; }
// Only the outer loopback ingress is adapted. Boot proofs, grants, allocation,
// signed registration and mailbox receipts run through the production router.
const worker = createRelayWorker();
export default {
  async fetch(request: Request, env: Env & { HARNESS_INSTANCE: string }): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/__harness/health") return Response.json({ instance: env.HARNESS_INSTANCE });
    if (url.pathname === "/__harness/matrix") {
      if (url.searchParams.has("latencyMs")) {
        const delay = Number(url.searchParams.get("latencyMs"));
        if (![0, 2000, 3000, 5000].includes(delay)) return new Response(null, { status: 400 });
        latencyMs = delay;
      }
      if (url.searchParams.has("holdApproval")) {
        holdApproval = url.searchParams.get("holdApproval") === "1";
        if (!holdApproval) for (const send of held.splice(0)) send();
      }
      if (url.searchParams.has("holdRegister")) {
        const value = url.searchParams.get("holdRegister");
        if (value !== "0" && value !== "1") return new Response(null, { status: 400 });
        releaseRegister(false);
        if (value === "1") {
          registerHold = { heldFrames: 0, epochs: [], startedAt: 0, endedAt: 0, expired: false };
          holdRegister = true;
        }
      }
      return Response.json({ latencyMs, holdApproval, held: held.length, holdRegister, registerHold });
    }
    if (url.pathname === "/__harness/metrics") return Response.json({ endpoints: Object.fromEntries(Object.entries(endpoints).map(([id, row]) => [id, { ...row, cuts: cuts[id] ?? 0 }])), injected });
    if (url.pathname === "/__harness/cut") {
      if (url.searchParams.has("appsExcept")) {
        const connector = url.searchParams.get("appsExcept");
        // Snapshot and arm in one turn. Membership activation may replace an
        // authenticated mailbox before the supervisor's next HTTP request;
        // retain that reconnect, but never arm an already retired Pair-only ID.
        const selected = appCutEndpoints(endpoints, connector);
        const before = Object.fromEntries(selected.map(id => [id, cuts[id] ?? 0]));
        for (const id of selected) cutRequests[id] = { generation: (cutRequests[id]?.generation ?? 0) + 1, applied: false };
        return Response.json({ before });
      }
      if (url.searchParams.get("immediate") === "1") {
        const endpoint = url.searchParams.get("endpoint")!;
        cutRequests[endpoint] = { generation: (cutRequests[endpoint]?.generation ?? 0) + 1, applied: false };
        return Response.json({ armed: true });
      }
      cutEndpoint = url.searchParams.get("endpoint")!;
      return Response.json({ armed: true });
    }
    if (url.pathname === "/__harness/reject") {
      rejectEndpoint = url.searchParams.get("endpoint")!;
      return Response.json({ armed: true });
    }
    const headers = new Headers(request.headers);
    if (latencyMs) await new Promise(resolve => setTimeout(resolve, latencyMs));
    headers.set("cf-connecting-ip", "127.0.0.1");
    const response = await worker.fetch(new Request(request, { headers }), env);
    if (url.pathname.includes("/blobs/")) {
      const encoded = request.headers.get("authorization")?.slice(12);
      if (encoded) {
        const proof = JSON.parse(atob(encoded.replace(/-/g, "+").replace(/_/g, "/")));
        const row = metrics(proof.body.endpoint);
        if (request.method === "PUT") row.put++; else row.get++;
      }
    }
    if (response.status !== 101) {
      const refused = url.searchParams.get("endpoint");
      if (refused && !url.searchParams.has("pair_id") && request.headers.get("upgrade")?.toLowerCase() === "websocket") {
        const row = metrics(refused);
        count(row.refusals, String(response.status));
        row.firstRefusalAt ??= Date.now();
      }
      return response;
    }
    const endpoint = url.searchParams.get("endpoint")!, row = metrics(endpoint);
    row.connects++;
    const upstream = response.webSocket!, pair = new WebSocketPair(), server = pair[1];
    server.accept();
    row.active++;
    let active = true;
    const retired = () => {
      if (active) { active = false; row.active--; }
    };
    // Workers forbid touching a different request's I/O objects. Each socket
    // observes only a plain control generation and closes in its own context.
    const requestAtOpen = cutRequests[endpoint];
    let seenCut = requestAtOpen?.applied ? requestAtOpen.generation : 0;
    const cutWatch = setInterval(() => {
      const request = cutRequests[endpoint];
      if (!request || request.generation <= seenCut || server.readyState !== WebSocket.OPEN) return;
      seenCut = request.generation;
      if (!request.applied) {
        request.applied = true;
        cuts[endpoint] = (cuts[endpoint] ?? 0) + 1;
      }
      retired();
      server.close(1012, "harness_boundary");
    }, 1);
    // Match real Stored receipts to publication sequences, so background ACKs
    // cannot be mistaken for acceptance of the chat currently being observed.
    const pendingPublications = new Map<string, { epoch: number; seq: number }>();
    upstream.addEventListener("message", event => {
      const frame = JSON.parse(String(event.data));
      count(row.output, frame.type);
      if (frame.type === "stored" && pendingPublications.has(frame.id)) {
        row.storedPublications.push(pendingPublications.get(frame.id)!);
        pendingPublications.delete(frame.id);
        if (row.storedPublications.length > 2048) row.storedPublications.shift();
      }
      if (frame.type === "error") count(row.errors, frame.code);
      if (server.readyState !== WebSocket.OPEN) return;
      server.send(event.data);
      if (cutEndpoint === endpoint && frame.type === "batch") {
        cutEndpoint = undefined;
        cuts[endpoint] = (cuts[endpoint] ?? 0) + 1;
        retired();
        server.close(1012, "harness_boundary");
      }
    });
    server.addEventListener("message", async event => {
      const frame = JSON.parse(String(event.data));
      if (latencyMs) await new Promise(resolve => setTimeout(resolve, latencyMs));
      // The outer ingress cannot decrypt an approval. Hold all publication
      // frames at this precisely armed boundary; signatures stay untouched.
      if (holdApproval && frame.type === "publish") {
        await new Promise<void>(resolve => held.push(resolve));
      }
      if (holdRegister && frame.type === "register") {
        registerHold.heldFrames++;
        const epoch = frame.list?.body?.epoch;
        registerHold.epochs.push(typeof epoch === "number" ? epoch : -1);
        if (!registerHold.startedAt) {
          registerHold.startedAt = Date.now();
          registerTimer = setTimeout(() => releaseRegister(true), REGISTER_HOLD_MS);
        }
        await new Promise<void>(resolve => heldRegister.push(resolve));
      }
      if (server.readyState !== WebSocket.OPEN || upstream.readyState !== WebSocket.OPEN) return;
      count(row.input, frame.type);
      if (frame.type === "wake_subscribe" && wakeDisabled) {
        server.send(canonical({ code: "unknown_operation", type: "error" })); return;
      }
      if (frame.type === "publish") {
        pendingPublications.set(frame.envelope.header.id, { epoch: frame.envelope.header.epoch, seq: frame.envelope.header.seq });
        if (pendingPublications.size > 2048) pendingPublications.delete(pendingPublications.keys().next().value!);
        row.publications.push({ seq: frame.envelope.header.seq, at: Date.now() });
        if (row.publications.length > 2048) row.publications.shift();
      }
      if (rejectEndpoint === endpoint && frame.type === "publish") {
        // Wire fault, never a fabricated rejection: the real relay verifies the
        // altered signature and returns its production refusal on this socket.
        rejectEndpoint = undefined; injected++;
        const signature = frame.envelope.signature;
        frame.envelope.signature = (signature[0] === '0' ? '1' : '0') + signature.slice(1);
        upstream.send(canonical(frame));
      } else upstream.send(event.data);
    });
    upstream.addEventListener("close", () => {
      retired();
      clearInterval(cutWatch);
      if (server.readyState === WebSocket.OPEN) server.close(1000);
    });
    server.addEventListener("close", () => {
      retired();
      clearInterval(cutWatch);
      if (upstream.readyState === WebSocket.OPEN) upstream.close(1000);
    });
    upstream.addEventListener("error", () => {
      retired();
      clearInterval(cutWatch);
      if (server.readyState === WebSocket.OPEN) server.close(1011);
    });
    server.addEventListener("error", () => {
      retired();
      clearInterval(cutWatch);
      if (upstream.readyState === WebSocket.OPEN) upstream.close(1011);
    });
    upstream.accept();
    return new Response(null, { status: 101, webSocket: pair[0] });
  },
};
