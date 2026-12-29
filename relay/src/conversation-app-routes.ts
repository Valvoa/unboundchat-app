// SPDX-License-Identifier: MIT
import * as contract from "./conversation-protocol";
import { isUuid } from "./auth";
import { parseCapabilityAcceptance } from "./app-protocol";
import { signRichInternalProof } from "./crypto";
import { INTERNAL_PROOF_TTL_SECONDS, MAX_JSON_BODY_BYTES } from "./limits";
import { parseAppMediaHeaders, mediaStatusHttp } from "./private-media";
import type { GatewayAccess } from "./types";
import { cloudLog } from "./grants/cloud-plan";

type JsonReader = (request: Request, maximum: number) => Promise<
  { ok: true; value: Record<string, unknown> } | { ok: false; status: number; code: string }>;
const json = (value: unknown, status = 200, headers?: HeadersInit) => {
  const actual=new Headers(headers);actual.set("cache-control","no-store");return Response.json(value,{status,headers:actual});
};
const invalid = () => json({error:"invalid_request"},422);
export function parseConversationQuery(url: URL): Record<string, unknown> | null {
  const result: Record<string, unknown> = {};
  for (const [name,value] of url.searchParams) {
    if (Object.hasOwn(result,name)) return null;
    if (["protocolVersion","capabilityRevision","expectedRevision","after","limit","topologyRevision","cursor"].includes(name)) {
      if (!/^(0|[1-9][0-9]*)$/.test(value) || !Number.isSafeInteger(Number(value))) return null;
      result[name]=Number(value);
    } else result[name]=value;
  }
  return result;
}
function exactKeys(value: Record<string,unknown>, keys: string[]): boolean {
  return Object.keys(value).length === keys.length && keys.every(key => Object.hasOwn(value,key));
}

/** V3 is deliberately separate from the installed v1/v2 request validators. */
export async function handleConversationAppRoute(
  request: Request, env: Env, access: GatewayAccess, suffix: string, readJson: JsonReader,
  readEmpty: (request: Request) => Promise<boolean>,
  applyGrant?: () => Promise<void>,
): Promise<Response | null> {
  const gateway = env.GATEWAY_RELAY.getByName(access.gatewayId);
  const url = new URL(request.url), parsed = parseConversationQuery(url);
  if (parsed === null) return invalid();
  const acceptance = parseCapabilityAcceptance(url.searchParams.getAll("accept"));
  if (acceptance === null || !contract.conversationRequiredCapabilities.every(name => acceptance.offered.has(name))) return json({error:"unsupported_capabilities"},406);
  const acceptedCapabilities = [...acceptance.accepted];
  const profile = {
    deviceId:parsed.deviceId as string,deviceGeneration:parsed.deviceGeneration as string,
    capabilityRevision:parsed.capabilityRevision as number,acceptedCapabilities,
  };
  const admission = {...access,...profile};
  const scope = () => contract.isV3Contract("ScopedQuery",parsed);
  const body = async () => readJson(request,MAX_JSON_BODY_BYTES);
  if (suffix === "devices") {
    if (request.method !== "POST") return json({error:"method_not_allowed"},405,{allow:"POST"});
    if (!exactKeys(parsed,["protocolVersion","accept"])) return invalid();
    const input = await body();
    if (!input.ok) return json({error:input.code},input.status);
    if (!contract.isV3Contract("DeviceRegistrationRequest",input.value)) return invalid();
    return json({protocolVersion:3,...await gateway.registerDevice({...access,deviceId:input.value.deviceId as string,initialConversationThreads:true})},201);
  }
  const mediaContext = /^devices\/([^/]+)\/media-context$/.exec(suffix);
  if (mediaContext !== null) {
    if (request.method !== "GET") return json({error:"method_not_allowed"},405,{allow:"GET"});
    if (!scope() || mediaContext[1] !== profile.deviceId) return invalid();
    return json({...await gateway.getMediaContext(admission),protocolVersion:3});
  }
  const capability = /^devices\/([^/]+)\/capability-profile$/.exec(suffix);
  if (capability !== null) {
    const deviceId=capability[1]!;
    if (request.method === "GET") {
      if (!exactKeys(parsed,["protocolVersion","accept","deviceGeneration"])) return invalid();
      return json({protocolVersion:3,...await gateway.getCapabilityProfile({...access,deviceId,deviceGeneration:parsed.deviceGeneration as string,acceptedCapabilities})});
    }
    if (request.method !== "PUT") return json({error:"method_not_allowed"},405,{allow:"GET, PUT"});
    if (!exactKeys(parsed,["protocolVersion","accept"])) return invalid();
    const input=await body();
    if (!input.ok) return json({error:input.code},input.status);
    if (!contract.isV3Contract("CapabilityProfileRequest",input.value)) return invalid();
    return json({protocolVersion:3,...await gateway.putCapabilityProfile({...access,deviceId,
      deviceGeneration:input.value.deviceGeneration as string,expectedRevision:input.value.expectedRevision as number,
      capabilities:input.value.capabilities as string[]})});
  }
  if (suffix === "conversations") {
    if (request.method !== "GET" || !contract.isV3Contract("ConversationListQuery",parsed)) return invalid();
    return json(await gateway.listConversations({...admission,after:parsed.after as number,
      ...(parsed.limit === undefined ? {} : {limit:parsed.limit as number}),
      ...(parsed.topologyRevision === undefined ? {} : {topologyRevision:parsed.topologyRevision as number})}));
  }
  const conversation=/^conversations\/([^/]+)$/.exec(suffix);
  if (conversation !== null) {
    if (!isUuid(conversation[1]!)) return invalid();
    if (!scope() || !["PATCH","DELETE"].includes(request.method)) return invalid();
    const input=await body();
    if (!input.ok) return json({error:input.code},input.status);
    if (!contract.isV3Contract(request.method === "PATCH" ? "PatchConversationRequest" : "DeleteConversationRequest",input.value)) return invalid();
    return json(await gateway.mutateConversation({...admission,conversationId:conversation[1]!,delete:request.method === "DELETE",
      request:input.value as unknown as contract.PatchConversationRequest | contract.DeleteConversationRequest}));
  }
  if (suffix === "actions") {
    if (request.method !== "POST" || !scope()) return invalid();
    const input=await body();
    if (!input.ok) return json({error:input.code},input.status);
    if (!contract.isConversationAction(input.value)) return invalid();
    const naming = request.headers.get("x-unbound-chat-naming-enabled");
    if (naming !== null && naming !== "true" && naming !== "false") {
      cloudLog("chat_naming_preference", "blocked", {
        errorType:"ValidationError",errorCode:"chat_naming_preference_invalid",
      });
      return invalid();
    }
    if (input.value.type !== "stop_run") await applyGrant?.();
    return json(await gateway.submitConversationAction({...admission,action:input.value,
      chatNamingEnabled:naming !== "false"}),
      input.value.type === "answer_prompt" || input.value.type === "stop_run" ? 202 : 201);
  }
  if (suffix === "events") {
    if (request.method !== "GET" || !contract.isV3Contract("EventsQuery",parsed)) return invalid();
    return json(await gateway.readEventsV3({...admission,afterCursor:parsed.after as number,
      ...(parsed.limit === undefined ? {} : {limit:parsed.limit as number})}));
  }
  const ack=/^devices\/([^/]+)\/ack$/.exec(suffix);
  if (ack !== null) {
    if (request.method !== "POST" || !scope() || ack[1] !== profile.deviceId) return invalid();
    const input=await body();
    if (!input.ok) return json({error:input.code},input.status);
    if (!contract.isV3Contract("AckRequest",input.value)) return invalid();
    return json({protocolVersion:3,...await gateway.acknowledge({...admission,throughCursor:input.value.throughCursor as number,
      ...(input.value.mediaDispositions === undefined ? {} : {mediaDispositions:input.value.mediaDispositions as contract.MediaDispositionInput[]})})});
  }
  if (suffix === "media") {
    if (request.method !== "POST" || !scope()) return invalid();
    const uploaded = await gateway.uploadConversationMedia({...admission,media:parseAppMediaHeaders(request.headers,3),body:request.body});
    const http=mediaStatusHttp({...uploaded.status,protocolVersion:2} as unknown as Parameters<typeof mediaStatusHttp>[0]);
    return json(uploaded.status,uploaded.first ? 201 : http.status,http.headers);
  }
  const mediaAction=/^media-actions\/([^/]+)$/.exec(suffix);
  if (mediaAction !== null) {
    if (!scope()) return invalid();
    if (request.method === "DELETE") {
      if (!await readEmpty(request)) return invalid();
      const result = await gateway.cancelMediaAction({...admission,mediaActionId:mediaAction[1]!});
      return new Response(null,{status:result === "cancelled" ? 204 : 202,headers:{
        "cache-control":"no-store",...(result === "pending" ? {"retry-after":"1"} : {}),
      }});
    }
    if (request.method !== "GET") return json({error:"method_not_allowed"},405,{allow:"GET, DELETE"});
    const status=await gateway.getConversationMediaStatus({...admission,mediaActionId:mediaAction[1]!});
    const http=mediaStatusHttp({...status,protocolVersion:2} as unknown as Parameters<typeof mediaStatusHttp>[0]);
    return json(status,http.status,http.headers);
  }
  const media=/^media\/([^/]+)$/.exec(suffix);
  if (suffix === "live" || media !== null) {
    if (request.method !== "GET" || !(media ? contract.isV3Contract("MediaDownloadQuery",parsed) : scope())) return invalid();
    if (media === null && request.headers.get("upgrade")?.toLowerCase() !== "websocket") return json({error:"websocket_required"},426);
    if (media !== null && !isUuid(media[1] ?? null)) return json({error:"media_not_found"},404);
    if (media !== null && request.headers.has("range")) return json({error:"range_not_supported"},416);
    const path=media ? `/v1/media-internal/${media[1]}/${parsed.eventId}` : "/v1/live-internal";
    const expiresAt=Math.floor(Date.now()/1000)+INTERNAL_PROOF_TTL_SECONDS;
    const address=media ? {channelId:parsed.channelId as string,conversationId:parsed.conversationId as string} : {};
    const proof=await signRichInternalProof({...access,...profile,protocolVersion:3,...address,method:"GET",path,expiresAt},env);
    return gateway.fetch(new Request(`https://gateway.internal${path}`,{method:"GET",headers:{
      ...(media ? {} : {upgrade:"websocket"}),
      "x-unbound-account-id":access.accountId,"x-unbound-account-generation":access.accountGeneration,
      "x-unbound-gateway-id":access.gatewayId,"x-unbound-gateway-generation":access.gatewayGeneration,
      "x-unbound-device-id":profile.deviceId,"x-unbound-device-generation":profile.deviceGeneration,
      "x-unbound-app-protocol":"rich","x-unbound-app-protocol-version":"3",
      "x-unbound-capability-revision":String(profile.capabilityRevision),"x-unbound-accepted-capabilities":acceptedCapabilities.join(","),
      "x-unbound-relay-internal-expires":String(expiresAt),"x-unbound-relay-internal-proof":proof,
      ...(media ? {"x-unbound-channel-id":address.channelId!,"x-unbound-conversation-id":address.conversationId!} : {}),
    },signal:request.signal}));
  }
  return null;
}
