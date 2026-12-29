// SPDX-License-Identifier: MIT
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { enrollGateway, type EnrolledGateway } from "./helpers";
import { fixtureAppFetch } from "./stock-fixture";

export const conversationCapabilities = [...fixedBaseV2Capabilities,"conversation_threads","history_gap_counts","interactive_prompts","linked_threads","live_stop","long_text","private_media","reaction_snapshots","reply_references","rich_text_events","transient_status"] as const;
export async function conversationFixture() {
  const gateway=await enrollGateway();
  const root=await gateway.stub.createChannel({...gateway.access,displayName:"Conversation root"});
  const deviceId=crypto.randomUUID();
  const device=await gateway.stub.registerDevice({...gateway.access,deviceId});
  const profile=await gateway.stub.putCapabilityProfile({...gateway.access,deviceId,deviceGeneration:device.deviceGeneration,
    expectedRevision:0,capabilities:conversationCapabilities.filter(name => !(fixedBaseV2Capabilities as readonly string[]).includes(name)).sort()});
  return {gateway,root,profile};
}
export function conversationQuery(profile: {deviceId:string;deviceGeneration:string;capabilityRevision:number}) {
  return new URLSearchParams({protocolVersion:"3",accept:conversationCapabilities.join(","),deviceId:profile.deviceId,
    deviceGeneration:profile.deviceGeneration,capabilityRevision:String(profile.capabilityRevision)});
}
export function conversationRequest(setup: {gateway:EnrolledGateway;profile:{deviceId:string;deviceGeneration:string;capabilityRevision:number}},path:string,method="GET",body?:unknown,extra:Record<string,string>={}) {
  const query=conversationQuery(setup.profile);
  for (const [name,value] of Object.entries(extra)) query.set(name,value);
  return fixtureAppFetch(setup.gateway,`${path}?${query}`,{method,...(body === undefined ? {} : {body:JSON.stringify(body)})});
}
export function textAction(channelId:string,conversationId=crypto.randomUUID(),clientMessageId=crypto.randomUUID(),text="hello") {
  return {type:"send_text" as const,channelId,conversationId,clientMessageId,text};
}
