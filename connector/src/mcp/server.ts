// SPDX-License-Identifier: MIT
import type { DeliveryStore } from "../core/store";
import { CoreError, record, requireValue } from "../shared/errors";
import { equal, hash } from "../shared/security";
import { phoneTool } from "./catalog";
import { validArguments } from "./validation";
import { PhoneStore, toolError } from "./store";
import { PhoneBroker } from "./broker";
import type { PhoneAppTransport, PhoneReceipt, PhoneRequestEvent } from "./transport";
import { blobs, mediaLinks, mediaUri, MAX_MCP_MEDIA_BYTES } from "./media";

export interface PhoneMcpOptions {
  store: DeliveryStore;
  bindingId: string;
  transport?: PhoneAppTransport;
  port?: number;
  /** Test seam; production waits are always capped at 15 seconds. */
  waitMs?: number;
  now?: () => number;
}
const versions = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"];
function result(receipt: PhoneReceipt, bindingId = "") {
  const isError = receipt.error !== null;
  const unavailable = receipt.error && ["device_offline", "timed_out", "outcome_unknown", "provider_unavailable"].includes(receipt.error.code);
  return { isError, structuredContent: receipt, content: [{ type: "text", text: JSON.stringify(receipt) }, ...mediaLinks(bindingId, receipt),
    ...(unavailable ? [{ type: "text", text: "Phone tool not available right now. Check phone_request_status with this request_id before starting another operation." }] : [])] };
}
const rpcError = (id: unknown, code: number, message: string, status = 200) => Response.json({ jsonrpc: "2.0", id, error: { code, message } }, { status });

/** Stateless Streamable HTTP: POST JSON responses, no SSE stream or MCP session ID.
 * Hermes accepts this transport; operation_id, not a transport session, owns retries.
 */
export function startPhoneMcp(options: PhoneMcpOptions) {
  const store = new PhoneStore(options.store, options.bindingId);
  const now = options.now ?? Date.now;
  const waitMs = options.waitMs ?? 15000;
  requireValue(Number.isInteger(waitMs) && waitMs > 0 && waitMs <= 15000, "invalid_phone_timeout");
  let broker: PhoneBroker;
  let stopping = false;
  const server = Bun.serve({
    hostname: "127.0.0.1", port: options.port ?? store.config().port, maxRequestBodySize: 131072,
    async fetch(request) {
      let id: unknown = null;
      try {
        requireValue(!stopping, "phone_mcp_stopping", 503);
        const url = new URL(request.url);
        requireValue(request.headers.get("host") === `127.0.0.1:${server.port}`, "invalid_host", 403);
        requireValue(!request.headers.has("origin"), "browser_origin_denied", 403);
        requireValue(url.pathname === "/mcp/phone" && !url.search, "not_found", 404);
        requireValue(equal(request.headers.get("authorization") ?? "", `Bearer ${store.config().token}`), "unauthenticated", 401);
        if (request.method === "HEAD") return new Response(null, { headers: { "content-type": "application/json" } });
        // Streamable HTTP allows a server without a listening SSE stream to return 405.
        requireValue(request.method === "POST", "method_not_allowed", 405);
        const protocol = request.headers.get("mcp-protocol-version");
        requireValue(protocol === null || versions.includes(protocol), "unsupported_mcp_version", 400);
        requireValue(request.headers.get("content-type")?.split(";")[0]?.trim().toLowerCase() === "application/json", "unsupported_content_type", 415);
        const source = await request.text();
        requireValue(Buffer.byteLength(source) <= 131072, "payload_too_large", 413);
        let body: unknown;
        try { body = JSON.parse(source); }
        catch (error) { return rpcError(null, -32700, "Parse error", 400); }
        if (!record(body) || body.jsonrpc !== "2.0" || typeof body.method !== "string" || Object.keys(body).some(k => !["jsonrpc", "id", "method", "params"].includes(k)))
          return rpcError(null, -32600, "Invalid Request", 400);
        const hasId = Object.hasOwn(body, "id");
        if (hasId && !(typeof body.id === "string" && body.id.length <= 200 || typeof body.id === "number" && Number.isSafeInteger(body.id))) return rpcError(null, -32600, "Invalid Request", 400);
        id = hasId ? body.id : null;
        if (!hasId) {
          if (!["notifications/initialized", "notifications/cancelled"].includes(body.method)) return new Response(null, { status: 202 });
          // Cancelling an HTTP wait never proves an OS action was cancelled.
          return new Response(null, { status: 202 });
        }
        if (body.params !== undefined && !record(body.params)) return rpcError(id, -32602, "Invalid params");
        const params = (body.params ?? {}) as Record<string, unknown>;
        let answer: unknown;
        switch (body.method) {
          case "initialize":
            if (typeof params.protocolVersion !== "string" || !record(params.capabilities) || !record(params.clientInfo)) return rpcError(id, -32602, "Invalid params");
            answer = { protocolVersion: versions.includes(params.protocolVersion) ? params.protocolVersion : "2025-06-18",
              capabilities: { tools: {}, resources: {} }, serverInfo: { name: "unbound-phone", version: "1.0.0" },
              instructions: "Phone permission is decided on the phone. A conversation ID is only a claim. Reuse operation_id on retries; poll request status after timeouts." };
            break;
          case "ping": answer = {}; break;
          case "tools/list": answer = { tools: store.tools() }; break;
          case "resources/list": answer = { resources: [] }; break;
          case "resources/templates/list": answer = { resourceTemplates: [] }; break;
          case "resources/read": {
            if (typeof params.uri !== "string") return rpcError(id, -32602, "Invalid resource URI");
            let uri: URL;
            try { uri = new URL(params.uri); }
            catch (error) { return rpcError(id, -32602, "Invalid resource URI"); }
            const requestId = uri.pathname.split("/")[1] ?? "";
            const row = store.row(requestId);
            const receipt = store.get(requestId, now());
            if (!row || !receipt || receipt.state !== "succeeded") return rpcError(id, -32002, "Resource not found");
            const event = JSON.parse(row.event) as PhoneRequestEvent;
            const blob = blobs(receipt.result).find(blob => mediaUri(options.bindingId, requestId, blob.media_id) === params.uri);
            if (!blob || blob.expires_at_ms <= now() || !store.enabled(event.tool)) return rpcError(id, -32002, "Resource not found");
            if (!options.transport?.readPhoneMedia) return rpcError(id, -32002, "Phone media not available right now");
            if (blob.size_bytes > MAX_MCP_MEDIA_BYTES) return rpcError(id, -32002, "Media exceeds MCP limit; request a smaller range");
            let timer: ReturnType<typeof setTimeout> | undefined;
            let data: Uint8Array;
            try {
              data = await Promise.race([
                options.transport.readPhoneMedia(options.bindingId, event.phone_id, blob.media_id, MAX_MCP_MEDIA_BYTES),
                new Promise<never>((_resolve, reject) => { timer = setTimeout(() => reject(new CoreError("timed_out", 408)), 15000); }),
              ]);
            } finally { clearTimeout(timer); }
            requireValue(data.byteLength === blob.size_bytes && hash(data) === blob.sha256, "invalid_phone_media");
            // Recheck after async media retrieval: grants can be revoked while waiting.
            requireValue(store.enabled(event.tool) && blob.expires_at_ms > now(), "permission_revoked", 403);
            answer = { contents: [{ uri: params.uri, mimeType: blob.mime, blob: Buffer.from(data).toString("base64") }] };
            break;
          }
          case "tools/call": {
            const tool = typeof params.name === "string" ? phoneTool(params.name) : undefined;
            if (!tool) return rpcError(id, -32602, "Unknown tool");
            if (!store.enabled(tool.name)) { answer = result(toolError("permission_missing")); break; }
            const prior = record(params.arguments) && typeof params.arguments.operation_id === "string" ? store.prior(tool.name, params.arguments.operation_id) : null;
            const admittedAt = prior ? (JSON.parse(prior.event) as PhoneRequestEvent).created_at_ms : now();
            if (!validArguments(tool, params.arguments, admittedAt)) return rpcError(id, -32602, "Invalid tool arguments");
            const args = params.arguments;
            if (tool.name === "phone_capabilities") {
              answer = result({ request_id: "", state: "succeeded", effect: "confirmed", result: {
                phones: broker.phones(), supported_tools: store.tools().map(t => t.name), grant_revision: null,
                last_contact_ms: null, context_verified: false,
              }, error: null, expires_at_ms: 0 });
            } else if (tool.name === "phone_request_status") {
              answer = result(store.get(args.request_id as string, now()) ?? toolError("not_found", args.request_id as string), options.bindingId);
            } else if (tool.name === "phone_request_cancel") {
              answer = result(broker.cancel(args.request_id as string));
            } else {
              if (args.conversation_id !== null) {
                try { options.store.conversation(options.bindingId, args.conversation_id as string); }
                catch (error) { answer = result(toolError("context_unverified")); break; }
              }
              answer = result(await broker.call(tool.name, args), options.bindingId);
            }
            break;
          }
          default: return rpcError(id, -32601, "Method not found");
        }
        return Response.json({ jsonrpc: "2.0", id, result: answer });
      } catch (error) {
        options.store.log("phone_mcp_rejected");
        return rpcError(id, -32603, error instanceof CoreError ? error.code : "internal_error", error instanceof CoreError ? error.status : 500);
      }
    },
  });
  try {
    store.setPort(server.port!);
    broker = new PhoneBroker(store, options.transport, waitMs, now);
  } catch (error) {
    void server.stop(true);
    options.transport?.detachPhone?.(options.bindingId);
    throw error;
  }
  return {
    url: `http://127.0.0.1:${server.port}/mcp/phone`,
    get config() { return store.config(); },
    setToolEnabled(name: string, enabled: boolean) { store.setEnabled(name, enabled); broker.signal(); },
    async stop() { stopping = true; broker.stop(); await server.stop(true); },
  };
}
