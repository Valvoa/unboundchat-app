// SPDX-License-Identifier: MIT
import { conversationRequiredCapabilities, isV3Contract } from "../../../relay/src/conversation-protocol";
import type { AckRequest, CapabilityProfileRequest, PatchConversationRequest, DeleteConversationRequest, ConversationAction, ScopedQuery } from "../../../relay/src/conversation-protocol";
import type { AppPort, AppTransport, OutboundDelivery } from "./app-transport";
import { CoreError, record, requireValue } from "../shared/errors";
import { equal } from "../shared/security";
export const devCapabilities = [...conversationRequiredCapabilities, "reply_references", "interactive_prompts", "live_stop", "private_media", "reaction_snapshots", "rich_text_events", "transient_status"];
/** A deliberately local harness. It shares the loopback Bun listener and uses
 * its own random bearer. Production transports implement AppTransport instead.
 */
export class LoopbackDevTransport implements AppTransport {
  private port!: AppPort;
  constructor(private readonly token: string) {
  }
  attach(port: AppPort) {
    this.port = port;
  }
  publish(_delivery: OutboundDelivery): void {
  }
  transient(_gatewayId: string, _event: unknown): void {
  }
  async close(): Promise<void> {
  }
  async fetch(request: Request): Promise<Response | undefined> {
    const url = new URL(request.url);
    if (!url.pathname.startsWith("/v1/relay/"))
      return undefined;
    requireValue(equal(request.headers.get("authorization") ?? "", `Bearer ${this.token}`), "unauthenticated", 401);
    requireValue(!request.headers.has("origin"), "browser_origin_denied", 403);
    if (url.pathname === "/v1/relay/protocol") {
      requireValue(request.method === "GET", "method_not_allowed", 405);
      const query = this.query(url, ["maxVersion", "accept"]);
      requireValue(query.maxVersion === "3" && isV3Contract("ScopedQuery", {
        protocolVersion: 3, accept: query.accept, deviceId: "11111111-1111-4111-8111-111111111111", deviceGeneration: "11111111-1111-4111-8111-111111111111", capabilityRevision: 0
      }), "unsupported_protocol", 406);
      const accepted = devCapabilities.filter(c => query.accept!.split(",").includes(c));
      return Response.json({
        protocolVersion: 3, capabilities: accepted, actions: ["send_text", ...(accepted.includes("reply_references") ? ["send_reply"] : []), ...(accepted.includes("interactive_prompts") ? ["answer_prompt"] : []), ...(accepted.includes("live_stop") ? ["stop_run"] : []), ...(accepted.includes("private_media") ? ["send_media"] : [])], eventTypes: ["message_created", "message_edited"]
      });
    }
    const match = /^\/v1\/relay\/gateways\/(gw-[A-Za-z0-9._-]+)(\/.*)$/.exec(url.pathname);
    requireValue(match, "not_found", 404);
    const id = match[1]!, path = match[2]!;
    const device = /^\/devices\/([^/]+)(?:\/(capability-profile|ack))?$/.exec(path);
    if (path === "/devices" && request.method === "POST") {
      this.unscoped(url);
      const input = await this.body(request);
      requireValue(isV3Contract("DeviceRegistrationRequest", input), "invalid_request");
      return Response.json(this.port.register(id, input.deviceId as string), { status: 201 });
    }
    if (device?.[2] === "capability-profile") {
      const query = this.query(url, ["protocolVersion", "accept", ...(request.method === "GET" ? ["deviceGeneration"] : [])]);
      this.offer(query);
      if (request.method === "GET")
        return Response.json(this.port.profile(id, device[1]!, query.deviceGeneration!));
      requireValue(request.method === "PUT", "method_not_allowed", 405);
      const input = await this.body(request);
      requireValue(isV3Contract("CapabilityProfileRequest", input), "invalid_request");
      return Response.json(this.port.profile(id, device[1]!, input.deviceGeneration as string, input as unknown as CapabilityProfileRequest));
    }
    const extra = path === "/conversations" ? ["after", "limit", "topologyRevision"] : path === "/events" ? ["after", "limit"] : path.startsWith("/media/") ? ["eventId", "channelId", "conversationId"] : [];
    const query = this.query(url, ["protocolVersion", "accept", "deviceId", "deviceGeneration", "capabilityRevision", ...extra]);
    const scope: ScopedQuery = {
      protocolVersion: Number(query.protocolVersion) as 3, accept: query.accept!, deviceId: query.deviceId!, deviceGeneration: query.deviceGeneration!, capabilityRevision: this.integer(query.capabilityRevision)
    };
    this.port.authorize(id, scope);
    if (path === "/actions") {
      requireValue(request.method === "POST", "method_not_allowed", 405);
      const result = await this.port.submit(id, scope, await this.body(request) as unknown as ConversationAction);
      return Response.json(result.value, { status: result.status });
    }
    if (path === "/conversations") {
      requireValue(request.method === "GET", "method_not_allowed", 405);
      return Response.json(this.port.conversations(id, scope, this.integer(query.after), this.limit(query.limit), query.topologyRevision === undefined ? undefined : this.integer(query.topologyRevision)));
    }
    const conversation = /^\/conversations\/([^/]+)$/.exec(path);
    if (conversation) {
      requireValue(request.method === "PATCH" || request.method === "DELETE", "method_not_allowed", 405);
      return Response.json(await this.port.mutate(id, scope, conversation[1]!, await this.body(request) as unknown as PatchConversationRequest | DeleteConversationRequest, request.method === "DELETE"));
    }
    if (path === "/events") {
      requireValue(request.method === "GET", "method_not_allowed", 405);
      return Response.json(this.port.events(id, scope, this.integer(query.after), this.limit(query.limit)));
    }
    if (device?.[2] === "ack") {
      requireValue(request.method === "POST", "method_not_allowed", 405);
      requireValue(device[1] === scope.deviceId, "device_mismatch", 403);
      return Response.json(this.port.ack(id, scope, await this.body(request) as unknown as AckRequest));
    }
    if (path === "/media") {
      requireValue(request.method === "POST", "method_not_allowed", 405);
      const result = await this.port.upload(id, scope, request);
      return Response.json(result.value, { status: result.first ? 201 : 200 });
    }
    const status = /^\/media-actions\/([^/]+)$/.exec(path);
    if (status) {
      requireValue(request.method === "GET", "method_not_allowed", 405);
      return Response.json(this.port.mediaStatus(id, scope, status[1]!));
    }
    const media = /^\/media\/([^/]+)$/.exec(path);
    if (media) {
      requireValue(request.method === "GET", "method_not_allowed", 405);
      const address = { eventId: query.eventId!, channelId: query.channelId!, conversationId: query.conversationId! };
      requireValue(isV3Contract("MediaDownloadQuery", { ...scope, ...address }), "invalid_query", 400);
      return this.port.download(id, scope, media[1]!, address);
    }
    throw new CoreError("not_found", 404);
  }
  private query(url: URL, keys: string[]): Record<string, string> {
    const query: Record<string, string> = {};
    for (const [key, value] of url.searchParams) {
      requireValue(keys.includes(key) && !Object.hasOwn(query, key), "invalid_query", 400);
      query[key] = value;
    }
    return query;
  }
  private offer(query: Record<string, string>) {
    requireValue(query.protocolVersion === "3" && typeof query.accept === "string" && conversationRequiredCapabilities.every(c => query.accept!.split(",").includes(c)), "unsupported_protocol", 406);
  }
  private unscoped(url: URL) {
    this.offer(this.query(url, ["protocolVersion", "accept"]));
  }
  private integer(value: string | undefined): number {
    requireValue(value !== undefined && /^(0|[1-9][0-9]*)$/.test(value) && Number.isSafeInteger(Number(value)), "invalid_query", 400);
    return Number(value);
  }
  private limit(value: string | undefined): number {
    const limit = value === undefined ? 50 : this.integer(value);
    requireValue(limit > 0 && limit <= 100, "invalid_query", 400);
    return limit;
  }
  private async body(request: Request): Promise<Record<string, unknown>> {
    requireValue(Number(request.headers.get("content-length") ?? 0) <= 65536, "payload_too_large", 413);
    const text = await request.text();
    requireValue(Buffer.byteLength(text) <= 65536, "payload_too_large", 413);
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
}
