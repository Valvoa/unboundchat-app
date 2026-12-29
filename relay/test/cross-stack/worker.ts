// SPDX-License-Identifier: MIT
import { DurableObject } from "cloudflare:workers";
import { GatewayRelay, GatewayDirectory } from "../../src/index";
import { boundedBody, canonical, decode } from "../../src/mailbox/wire";
import { mutate } from "./mutations";
export { GatewayRelay, GatewayDirectory };

type HarnessEnv = Env & { HARNESS_INSTANCE: string; HARNESS_CONTROL: DurableObjectNamespace<HarnessControl> };

/** Opaque bootstrap spool, deliberately separate from the production mailbox. */
export class HarnessControl extends DurableObject<HarnessEnv> {
  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    if (request.method === "POST") {
      const frame = decode(await boundedBody(request, 150000)) as any;
      if (frame.type !== "pair" || !/^[0-9a-f]{32}$/.test(frame.pair_id) || frame.envelope?.header?.recipients?.length !== 1) return new Response(null, { status: 400 });
      const key = `${frame.pair_id}:${frame.envelope.header.recipients[0].id}:${frame.envelope.header.id}`;
      if (this.ctx.storage.sql.exec("SELECT count(*) AS n FROM harness_pairs").one().n as number >= 64) return new Response(null, { status: 429 });
      this.ctx.storage.sql.exec("INSERT OR IGNORE INTO harness_pairs VALUES(?,?)", key, canonical(frame));
      return Response.json({ stored: true });
    }
    const prefix = `${url.searchParams.get("pair")}:${url.searchParams.get("endpoint")}:`;
    const rows = this.ctx.storage.sql.exec<{ wire: string }>("SELECT wire FROM harness_pairs WHERE id>=? AND id<? ORDER BY rowid", prefix, prefix + "z").toArray();
    return new Response(canonical({ frames: rows.map(r => JSON.parse(r.wire)) }));
  }
  constructor(ctx: DurableObjectState, env: HarnessEnv) {
    super(ctx, env);
    ctx.storage.sql.exec("CREATE TABLE IF NOT EXISTS harness_pairs(id TEXT PRIMARY KEY,wire TEXT NOT NULL)");
  }
}

/** Never deployed: reachable only through the loopback-only harness config. */
export default {
  async fetch(request: Request, env: HarnessEnv): Promise<Response> {
    const url = new URL(request.url);
    if (!/^[0-9a-f]{32}$/.test(env.HARNESS_INSTANCE ?? "")) return new Response(null, { status: 503 });
    if (url.pathname === "/__harness/health") return Response.json({ instance: env.HARNESS_INSTANCE });
    if (url.pathname === "/__harness/provision" && request.method === "POST") {
      const input = decode(await boundedBody(request, 8192)) as any;
      await env.GATEWAY_RELAY.getByName(input.binding).initializeMailbox(input);
      return Response.json({ provisioned: true });
    }
    if (url.pathname === "/__harness/pair") return env.HARNESS_CONTROL.getByName(env.HARNESS_INSTANCE).fetch(request);
    const blob = /^\/e2e\/v1\/blobs\/(gw-[A-Za-z0-9_-]{1,80})\//.exec(url.pathname);
    if (url.pathname === "/e2e/v1") {
      // Adapt public routing to the hosted query contract. Authority is still
      // the production challenge/signature, never this header.
      const encoded = request.headers.get("unbound-route");
      if (!encoded || encoded.length > 1024) return new Response(null, { status: 400 });
      const route = JSON.parse(atob(encoded.replace(/-/g, "+").replace(/_/g, "/")));
      url.searchParams.set("binding", route.binding);
      url.searchParams.set("endpoint", route.endpoint);
    } else if (!blob) return Response.json({ error: "downgrade_refused" }, { status: 409 });
    const binding = blob?.[1] ?? url.searchParams.get("binding")!;
    const response = await env.GATEWAY_RELAY.getByName(binding).fetch(new Request(url, request));
    const attack = request.headers.get("x-harness-attack");
    if (!attack || response.status !== 101) return response;
    const upstream = response.webSocket!, pair = new WebSocketPair(), server = pair[1];
    server.accept();
    upstream.addEventListener("message", e => server.send(canonical(mutate(JSON.parse(String(e.data)), attack))));
    server.addEventListener("message", e => upstream.send(e.data));
    upstream.addEventListener("close", () => server.close(1000));
    server.addEventListener("close", () => upstream.close(1000));
    upstream.addEventListener("error", () => server.close(1011));
    server.addEventListener("error", () => upstream.close(1011));
    upstream.accept();
    return new Response(null, { status: 101, webSocket: pair[0] });
  },
};
