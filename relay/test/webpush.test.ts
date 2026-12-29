// SPDX-License-Identifier: MIT
import { afterEach, describe, expect, it, vi } from "vitest";
import { WebPushClient } from "../src/webpush";
import { base64url, encryptWake, vapidAuthorization } from "../src/webpush-crypto";
import { parseWebPushTarget, publicPushAddress, validatePushEndpoint } from "../src/webpush-endpoint";
import type { WebPushTransport } from "../src/webpush-transport";
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { enrollGateway } from "./helpers";

async function keys() {
  const pair = await crypto.subtle.generateKey({name:"ECDH",namedCurve:"P-256"},true,["deriveBits"]);
  if (!("publicKey" in pair)) throw new Error("fixture_key_invalid");
  const raw = await crypto.subtle.exportKey("raw",pair.publicKey);
  if (!(raw instanceof ArrayBuffer)) throw new Error("fixture_key_invalid");
  const publicKey = base64url(new Uint8Array(raw));
  const signer = await crypto.subtle.generateKey({name:"ECDSA",namedCurve:"P-256"},true,["sign","verify"]);
  if (!("publicKey" in signer)) throw new Error("fixture_key_invalid");
  const jwk = await crypto.subtle.exportKey("jwk",signer.privateKey);
  return {pair,signer,jwk,publicKey,auth:base64url(new Uint8Array(16).fill(7))};
}
const wake = {eventType:"unbound_relay_event" as const,gatewayId:"gateway",channelId:"channel",eventId:"event",cursor:1};
const endpoint = "https://push.example.org/opaque?up=1";
afterEach(() => vi.restoreAllMocks());

describe("UnifiedPush endpoint SSRF guard", () => {
  it.each([
    "http://ntfy.sh/topic", "https://user:password@ntfy.sh/topic", "https://ntfy.sh/topic#fragment",
    "https://127.0.0.1/push", "https://127.1/push", "https://2130706433/push", "https://0x7f000001/push",
    "https://10.1.2.3/push", "https://172.16.0.1/push", "https://192.168.1.1/push", "https://169.254.169.254/latest",
    "https://100.64.0.1/push", "https://0.0.0.0/push", "https://224.0.0.1/push", "https://[::1]/push",
    "https://[::ffff:127.0.0.1]/push", "https://[fd00::1]/push", "https://[fe80::1]/push",
    "https://[2002:7f00:1::]/push", "https://localhost/push", "https://host.local/push",
    "https://metadata.google.internal/push", "https://ntfy.sh:8443/push", "https://ntfy.sh/" + "x".repeat(4096),
  ])("refuses %s", input => expect(() => validatePushEndpoint(input)).toThrow());
  it("preserves the opaque query and permits public addresses", () => {
    expect(validatePushEndpoint(endpoint).href).toBe(endpoint);
    expect(publicPushAddress("1.1.1.1")).toBe(true);
    expect(publicPushAddress("2606:4700::1111")).toBe(true);
    expect(publicPushAddress("2001:4860:4860::8888")).toBe(true);
    expect(publicPushAddress("2001:db8::1")).toBe(false);
    expect(publicPushAddress("2001::1")).toBe(false);
  });
});

describe("RFC WebPush", () => {
  it("sends all three content-free server alerts through WebPush", async () => {
    const k = await keys();
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    const transport = vi.fn<WebPushTransport>(async (_url, _ip, _headers, body, _signal, closed) => {
      expect(body.length).toBeGreaterThan(100);
      closed(); return { status: 201, retryAfter: null };
    });
    const client = new WebPushClient({ environment: { WEBPUSH_VAPID_JWK: JSON.stringify(k.jwk), WEBPUSH_VAPID_SUBJECT: "mailto:ops@example.org" },
      isCurrent: () => true, resolver: async () => ["1.1.1.1"], transport });
    const target = JSON.stringify({ endpoint, p256dh: k.publicKey, auth: k.auth });
    for (const event of ["server_offline", "server_recovered", "server_outage_summary"] as const) {
      expect((await client.sendServerAlert(target, { binding: "gw-test", event, time: 1800000000000 })).outcome).toBe("success");
    }
    expect(transport).toHaveBeenCalledTimes(3);
    expect((await client.sendServerAlert(target, { binding: "gw-test", event: "server_offline", time: 1, text: "private-canary" } as never)).outcome).toBe("configuration");
    expect(transport).toHaveBeenCalledTimes(3);
    expect(JSON.stringify(logs.mock.calls)).toContain("webpush_payload_invalid");
    expect(JSON.stringify(logs.mock.calls)).not.toContain("private-canary");
  });
  it("encrypts an independently decryptable single final record", async () => {
    const k = await keys();
    const clear = new TextEncoder().encode("content-free wake");
    const encrypted = await encryptWake(clear, k.publicKey, k.auth);
    expect(Array.from(encrypted.slice(16,21))).toEqual([0,0,16,0,65]);
    const salt = encrypted.slice(0,16);
    const sender = await crypto.subtle.importKey("raw",encrypted.slice(21,86),{name:"ECDH",namedCurve:"P-256"},false,[]);
    const algorithm = {name:"ECDH",public:sender};
    const shared = await crypto.subtle.deriveBits(algorithm,k.pair.privateKey,256);
    const info = new TextEncoder().encode("WebPush: info\0");
    const receiver = Uint8Array.from(atob(k.publicKey.replace(/-/g,"+").replace(/_/g,"/")+"="),c=>c.charCodeAt(0));
    const allInfo = new Uint8Array(info.length+130); allInfo.set(info);allInfo.set(receiver,info.length);allInfo.set(encrypted.slice(21,86),info.length+65);
    const auth = await crypto.subtle.importKey("raw",new Uint8Array(16).fill(7),"HKDF",false,["deriveBits"]);
    // Independent HKDF API, rather than reusing the sender's HMAC implementation.
    const input = await crypto.subtle.importKey("raw",shared,"HKDF",false,["deriveBits"]);
    void auth;
    const ikm = await crypto.subtle.deriveBits({name:"HKDF",hash:"SHA-256",salt:new Uint8Array(16).fill(7),info:allInfo},input,256);
    const ikey = await crypto.subtle.importKey("raw",ikm,"HKDF",false,["deriveKey","deriveBits"]);
    const cek = await crypto.subtle.deriveKey({name:"HKDF",hash:"SHA-256",salt,info:new TextEncoder().encode("Content-Encoding: aes128gcm\0")},ikey,{name:"AES-GCM",length:128},false,["decrypt"]);
    const nonce = await crypto.subtle.deriveBits({name:"HKDF",hash:"SHA-256",salt,info:new TextEncoder().encode("Content-Encoding: nonce\0")},ikey,96);
    const decoded = new Uint8Array(await crypto.subtle.decrypt({name:"AES-GCM",iv:nonce},cek,encrypted.slice(86)));
    expect(Array.from(decoded)).toEqual([...clear,2]);
  });
  it("signs VAPID for the endpoint origin", async () => {
    const k = await keys();
    const header = await vapidAuthorization(k.jwk as JsonWebKey,"mailto:ops@example.org",new URL(endpoint).origin,1000000);
    const token = /^vapid t=([^,]+),/.exec(header)![1]!;
    const [head,body,sig] = token.split(".");
    const decode = (v: string) => Uint8Array.from(atob(v.replace(/-/g,"+").replace(/_/g,"/").padEnd(Math.ceil(v.length/4)*4,"=")),c=>c.charCodeAt(0));
    expect(JSON.parse(new TextDecoder().decode(decode(body!)))).toEqual({aud:"https://push.example.org",sub:"mailto:ops@example.org",exp:44200});
    expect(await crypto.subtle.verify({name:"ECDSA",hash:"SHA-256"},k.signer.publicKey,decode(sig!),new TextEncoder().encode(`${head}.${body}`))).toBe(true);
  });
  it.each([201,404,410,429,401,403,302,503])("maps HTTP %i and never exposes endpoint or payload in logs", async status => {
    const k = await keys(); const logs = vi.spyOn(console,"log").mockImplementation(()=>{});
    let sent = 0;
    const client = new WebPushClient({environment:{WEBPUSH_VAPID_JWK:JSON.stringify(k.jwk),WEBPUSH_VAPID_SUBJECT:"mailto:ops@example.org"},isCurrent:()=>true,
      resolver:async()=>["1.1.1.1"],transport:async(url,address,headers,body,_signal,settled)=>{
        sent++;expect(url.href).toBe(endpoint);expect(address).toBe("1.1.1.1");expect(headers["Content-Encoding"]).toBe("aes128gcm");
        expect(new TextDecoder().decode(body)).not.toContain("gateway");settled();return {status,retryAfter:"60"};
      }});
    const result = await client.send(JSON.stringify({endpoint,p256dh:k.publicKey,auth:k.auth}),wake);
    expect(sent).toBe(1); expect(result.ioSettlement).toBe("settled");
    expect(result.outcome).toBe(status===201?"success":[404,410,302].includes(status)?"permanent_invalid_target":[401,403].includes(status)?"configuration":"transient");
    expect(JSON.stringify(logs.mock.calls)).not.toContain(endpoint);expect(JSON.stringify(logs.mock.calls)).not.toContain("channel");
    expect(logs.mock.calls.length).toBeGreaterThan(1);
  });
  it("refuses private DNS answers before transport", async () => {
    const k = await keys(); const transport = vi.fn<WebPushTransport>();const logs=vi.spyOn(console,"log").mockImplementation(()=>{});
    const client = new WebPushClient({environment:{WEBPUSH_VAPID_JWK:JSON.stringify(k.jwk),WEBPUSH_VAPID_SUBJECT:"mailto:ops@example.org"},isCurrent:()=>true,
      resolver:async()=>["1.1.1.1","10.0.0.1"],transport});
    expect((await client.send(JSON.stringify({endpoint,p256dh:k.publicKey,auth:k.auth}),wake)).outcome).toBe("permanent_invalid_target");
    expect(transport).not.toHaveBeenCalled();expect(JSON.stringify(logs.mock.calls)).toContain("webpush_private_address");
  });
  it("logs transport failure and missing configuration with fixed codes", async () => {
    const k=await keys();const logs=vi.spyOn(console,"log").mockImplementation(()=>{});
    const credential=JSON.stringify({endpoint,p256dh:k.publicKey,auth:k.auth});
    const missing=new WebPushClient({environment:{},isCurrent:()=>true});
    expect((await missing.send(credential,wake)).outcome).toBe("configuration");
    expect(JSON.stringify(logs.mock.calls)).toContain("webpush_configuration_missing");
    const broken=new WebPushClient({environment:{WEBPUSH_VAPID_JWK:JSON.stringify(k.jwk),WEBPUSH_VAPID_SUBJECT:"mailto:ops@example.org"},isCurrent:()=>true,
      resolver:async()=>{throw new Error("synthetic");}});
    expect((await broken.send(credential,wake)).outcome).toBe("transient");
    expect(JSON.stringify(logs.mock.calls)).toContain("webpush_send_failed");
  });
  it("keeps an uncertain timeout distinct and never launches after its deadline", async () => {
    const k=await keys();const logs=vi.spyOn(console,"log").mockImplementation(()=>{});
    let release!:(ips:string[])=>void;const lookup=new Promise<string[]>(resolve=>release=resolve);
    const transport=vi.fn<WebPushTransport>();
    const client=new WebPushClient({environment:{WEBPUSH_VAPID_JWK:JSON.stringify(k.jwk),WEBPUSH_VAPID_SUBJECT:"mailto:ops@example.org"},isCurrent:()=>true,
      timeoutMs:5,resolver:()=>lookup,transport});
    const result=await client.send(JSON.stringify({endpoint,p256dh:k.publicKey,auth:k.auth}),wake);
    expect(result.outcome).toBe("transient"); expect(result.messageDispatched).toBe(false);
    expect(JSON.stringify(logs.mock.calls)).toContain("push.webpush.timedOut");
    release(["1.1.1.1"]);await new Promise(resolve=>setTimeout(resolve,30));
    expect(transport).not.toHaveBeenCalled();
  });
  it("upgrades two-provider constraints without changing ciphertext or meters", async () => {
    const gateway=await enrollGateway();const deviceId=crypto.randomUUID();
    await gateway.stub.registerDevice({...gateway.access,deviceId});
    await gateway.stub.registerPushToken({...gateway.access,deviceId,provider:"fcm",token:"c123456789012345678901"});
    const before=await runInDurableObject(gateway.stub,(_instance,state)=>{
      const sql=state.storage.sql;
      const row=sql.exec<{token_ciphertext:ArrayBuffer;token_nonce:ArrayBuffer;token_revision:number}>("SELECT token_ciphertext,token_nonce,token_revision FROM device_push_registrations").one();
      const snapshot={ciphertext:Array.from(new Uint8Array(row.token_ciphertext)),nonce:Array.from(new Uint8Array(row.token_nonce)),revision:row.token_revision,
        meters:sql.exec("SELECT * FROM retained_totals").toArray()};
      sql.exec("DELETE FROM push_provider_admission WHERE provider='unifiedpush'");
      state.storage.transactionSync(()=>{
        for(const table of ["device_push_registrations","push_provider_admission"]){
          const ddl=sql.exec<{sql:string}>("SELECT sql FROM sqlite_master WHERE type='table' AND name=?",table).one().sql;
          const children=sql.exec<{sql:string}>("SELECT sql FROM sqlite_master WHERE tbl_name=? AND type IN ('trigger','index') AND sql IS NOT NULL",table).toArray();
          const columns=sql.exec<{name:string}>(`PRAGMA table_info(${table})`).toArray().map(c=>c.name).join(",");
          sql.exec(ddl.replace(/CREATE TABLE ["`]?\w+["`]?/i,`CREATE TABLE ${table}_old_fixture`).replace(/'fcm',\s*'apns',\s*'unifiedpush'/,"'fcm', 'apns'"));
          sql.exec(`INSERT INTO ${table}_old_fixture (${columns}) SELECT ${columns} FROM ${table}`);
          sql.exec(`DROP TABLE ${table}`);sql.exec(`ALTER TABLE ${table}_old_fixture RENAME TO ${table}`);
          for(const child of children)sql.exec(child.sql);
        }
      });
      return snapshot;
    });
    await evictDurableObject(gateway.stub,{webSockets:"close"});
    const restarted=env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    await runInDurableObject(restarted,(_instance,state)=>{
      const sql=state.storage.sql;
      const row=sql.exec<{token_ciphertext:ArrayBuffer;token_nonce:ArrayBuffer;token_revision:number}>("SELECT token_ciphertext,token_nonce,token_revision FROM device_push_registrations").one();
      expect({ciphertext:Array.from(new Uint8Array(row.token_ciphertext)),nonce:Array.from(new Uint8Array(row.token_nonce)),revision:row.token_revision,
        meters:sql.exec("SELECT * FROM retained_totals").toArray()}).toEqual(before);
      expect(sql.exec("SELECT * FROM push_provider_admission").toArray()).toHaveLength(3);
    });
    const k=await keys();
    await restarted.registerPushToken({...gateway.access,deviceId,provider:"unifiedpush",token:JSON.stringify({endpoint,p256dh:k.publicKey,auth:k.auth})});
    expect((await restarted.testReadPushRegistration({...gateway.access,deviceId}))?.provider).toBe("unifiedpush");
  });
  it("registers, rotates and revokes an encrypted UnifiedPush target", async () => {
    const gateway=await enrollGateway();const k=await keys();const deviceId=crypto.randomUUID();
    await gateway.stub.registerDevice({...gateway.access,deviceId});
    const token=JSON.stringify({endpoint,p256dh:k.publicKey,auth:k.auth});
    parseWebPushTarget(token);
    await gateway.stub.registerPushToken({...gateway.access,deviceId,provider:"unifiedpush",token});
    expect(await gateway.stub.testReadPushRegistration({...gateway.access,deviceId})).toMatchObject({provider:"unifiedpush",token,tokenRevision:1});
    await gateway.stub.registerPushToken({...gateway.access,deviceId,provider:"unifiedpush",token:token.replace("opaque","rotated")});
    await runInDurableObject(gateway.stub,(_instance,state)=>{
      expect(state.storage.sql.exec<{version:number}>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version).toBe(19);
      expect(state.storage.kv.get("push-provider-schema:v1")).toBe(1);
      expect(state.storage.sql.exec("SELECT * FROM push_provider_admission").toArray()).toHaveLength(3);
      expect(JSON.stringify(state.storage.sql.exec("SELECT * FROM device_push_registrations").toArray())).not.toContain(endpoint);
    });
    await gateway.stub.revokePushToken({...gateway.access,deviceId});
    expect(await gateway.stub.testReadPushRegistration({...gateway.access,deviceId})).toBeNull();
    void env;
  });
});
