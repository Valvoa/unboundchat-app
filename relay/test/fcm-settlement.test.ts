// SPDX-License-Identifier: MIT
import { describe, expect, it } from "vitest";
import { FcmClient } from "../src/fcm";
import { buildWakePayload } from "../src/push";
import { serviceAccountJson, testFid } from "./fcm-test-helpers";

const payload = buildWakePayload({gatewayId:"gateway",channelId:"channel",eventId:"event",sequence:1});
describe("FCM request settlement authority", () => {
  it.each([429,503])("separates fully consumed OAuth %s refusal from message dispatch", async(status) => {
    let messages = 0;
    const client = new FcmClient({credentialRevision:"1",serviceAccountJson:await serviceAccountJson(),fetcher:async(input)=>{
      if(String(input)==="https://oauth2.googleapis.com/token") return new Response("optional malformed body",{status});
      messages++;return Response.json({name:"accepted"});
    }});
    expect(await client.send(testFid,payload)).toMatchObject({outcome:"transient",messageDispatched:false,ioSettlement:"settled"});
    expect(messages).toBe(0);
  });
  it.each([429,503])("separates fully consumed FCM %s refusal from unknown transport", async(status) => {
    const client = new FcmClient({credentialRevision:"1",serviceAccountJson:await serviceAccountJson(),fetcher:async(input)=>
      String(input)==="https://oauth2.googleapis.com/token" ? Response.json({access_token:"synthetic",expires_in:3600}) : new Response("optional body",{status})});
    expect(await client.send(testFid,payload)).toMatchObject({outcome:"transient",messageDispatched:true,ioSettlement:"settled"});
  });
  it.each([200,503])("does not settle oversized FCM %s until actual cancellation completes", async(status) => {
    let completeCancel!:()=>void;
    const cancellation = new Promise<void>((resolve)=>completeCancel=resolve);
    let cancellationStarted = false;
    const client = new FcmClient({credentialRevision:"1",serviceAccountJson:await serviceAccountJson(),requestTimeoutMs:5,fetcher:async(input)=>
      String(input)==="https://oauth2.googleapis.com/token" ? Response.json({access_token:"synthetic",expires_in:3600}) : new Response(new ReadableStream({
        start(controller){controller.enqueue(new Uint8Array(20_000));},
        cancel(){cancellationStarted=true;return cancellation;}
      }),{status})});
    try {
      const result = await client.send(testFid,payload);
      expect(cancellationStarted).toBe(true);
      expect(result).toMatchObject({messageDispatched:true,ioSettlement:"unknown"});
      expect(result.outcome).toBe("transient");
    } finally {completeCancel();}
  });
  it("records settled successful cancellation of an oversized rejection", async()=>{
    const client = new FcmClient({credentialRevision:"1",serviceAccountJson:await serviceAccountJson(),fetcher:async(input)=>
      String(input)==="https://oauth2.googleapis.com/token" ? Response.json({access_token:"synthetic",expires_in:3600}) : new Response(new ReadableStream({
        start(controller){controller.enqueue(new Uint8Array(20_000));},cancel(){}
      }),{status:503})});
    expect(await client.send(testFid,payload)).toMatchObject({outcome:"transient",messageDispatched:true,ioSettlement:"settled"});
  });
});
