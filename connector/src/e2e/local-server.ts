// SPDX-License-Identifier: MIT
import type { Server, ServerWebSocket } from "bun";
import { C, parseCanonical, utf8, canonical } from "./crypto";
import { LocalMailbox } from "./mailbox";
import { BootstrapMailbox } from "./bootstrap-mailbox";
interface Peer {
  binding: string;
  endpoint: string;
  pair_id?: string;
}
interface SocketState {
  peer: Peer;
  challenge: ReturnType<LocalMailbox["challenge"]> | null;
  session: ReturnType<LocalMailbox["authenticate"]> | null;
  unsubscribe: (() => void) | null;
}
// Connector validators use plain Errors. Only reviewed protocol codes may
// cross the transport; library errors can contain SQL, paths or user bytes.
const errorCodes = new Map([
  ...["invalid_encoding", "invalid_shape", "limit_exceeded", "unauthenticated", "forbidden", "stale_epoch", "idempotency_conflict", "sequence_gap", "replay_rejected", "quota_exceeded", "recipient_mismatch", "untrusted_signer", "rotation_required", "list_rollback", "downgrade_refused", "revision_conflict", "pair_expired", "pair_used"].map(code => [code, code] as const),
  ["invalid_signature", "invalid_envelope"],
  ["storage_overflow", "quota_exceeded"],
  ["work_budget_exhausted", "quota_exceeded"],
  ["unsupported_operation", "downgrade_refused"],
  ["unsupported_version", "invalid_shape"],
]);
function errorCode(error: unknown): string {
  return error instanceof Error ? errorCodes.get(error.message) ?? "invalid_envelope" : "invalid_envelope";
}
/** The owning AuthProvider supplies public routing context. It is never authority to add a member. */
export function startLocalMailbox(options: {
  mailbox: LocalMailbox;
  bootstrap?: BootstrapMailbox;
  port: number;
  tls: {
    key: string;
    cert: string;
  };
  route: (request: Request) => Peer;
}): Pick<Server<SocketState>, "port" | "stop"> {
  const server = Bun.serve<SocketState>({
    hostname: "127.0.0.1", port: options.port, tls: options.tls, maxRequestBodySize: 65552,
    async fetch(request, server) {
      try {
        const url = new URL(request.url);
        if (request.headers.has("origin"))
          return new Response(null, { status: 403 });
        if (url.pathname.startsWith("/e2e/v1/blobs/"))
          return await options.mailbox.fetchBlob(request);
        if (url.pathname !== "/e2e/v1" || url.search || url.hash || request.method !== "GET")
          return new Response(null, { status: 403 });
        const peer = options.route(request), challenge = peer.pair_id ? null : options.mailbox.challenge(peer.binding, peer.endpoint);
        if (peer.pair_id && !options.bootstrap)
          return new Response(null, { status: 403 });
        if (server.upgrade(request, { data: { peer, challenge, session: null, unsubscribe: null } }))
          return;
        return new Response(null, { status: 426 });
      }
      catch (error) {
        return new Response(null, { status: 403 });
      }
    },
    websocket: {
      maxPayloadLength: 1048576, idleTimeout: 60,
      open(socket) {
        const pair = socket.data.peer.pair_id;
        if (pair && options.bootstrap) {
          socket.data.unsubscribe = options.bootstrap.subscribe(pair, socket.data.peer.endpoint, frame => socket.send(canonical(frame)));
          for (const frame of options.bootstrap.pending(pair, socket.data.peer.endpoint))
            socket.send(canonical(frame));
        }
        else
          socket.send(canonical({ type: "challenge", body: socket.data.challenge }));
      },
      message(socket, message) {
        try {
          if (typeof message !== "string")
            throw Error("invalid_encoding");
          let frame: any;
          try {
            frame = parseCanonical(utf8(message));
          }
          catch (error) {
            if (error instanceof SyntaxError || error instanceof TypeError)
              throw Error("invalid_encoding");
            throw error;
          }
          if (socket.data.peer.pair_id && options.bootstrap) {
            if (frame.pair_id !== socket.data.peer.pair_id || frame.envelope?.header.sender !== socket.data.peer.endpoint || frame.envelope?.header.binding !== socket.data.peer.binding)
              throw Error("forbidden");
            options.bootstrap.publish(frame);
          }
          else if (!socket.data.session) {
            if (!socket.data.challenge)
              throw Error("unauthenticated");
            const session = options.mailbox.authenticate(frame, socket.data.challenge);
            socket.data.session = session;
            socket.send(canonical({ type: "authenticated", session: session.id, expires: session.expires }));
            if (options.mailbox.list(session.binding)) socket.data.unsubscribe = options.mailbox.subscribePairOffers(session, offer => socket.send(canonical(offer)));
          }
          else {
            const result = options.mailbox.frame(socket.data.session, frame);
            if (frame.type === "live_open") { socket.data.unsubscribe?.(); socket.data.unsubscribe = null; }
            if (result)
              socket.send(canonical(result));
          }
        }
        catch (error) {
          const code = errorCode(error);
          socket.send(canonical({ type: "error", code }));
          if (code === "unauthenticated" || code === "forbidden")
            socket.close(4401, "unauthenticated");
        }
      },
      close(socket) {
        socket.data.unsubscribe?.();
        if (socket.data.session)
          options.mailbox.disconnect(socket.data.session);
      },
    },
  });
  const sweep = setInterval(() => { options.mailbox.sweep(); options.bootstrap?.sweep(); }, 1000);
  sweep.unref();
  return { get port() { return server.port; }, async stop(force?: boolean) { clearInterval(sweep); await server.stop(force); } };
}
