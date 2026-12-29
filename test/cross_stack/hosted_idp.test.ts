// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { hostedIdpHandler, startHostedIdp } from "./hosted_idp";
import { verifySupabaseBearer } from "../../relay/src/auth";

const probePath = "/rest/v1/rpc/is_own_auth_session_live";
function request(path = probePath, headers: Record<string, string> = {}) {
  return new Request(`http://127.0.0.1${path}`, {
    method: path === probePath ? "POST" : "GET",
    headers: {
      authorization: "Bearer synthetic-cross-stack-account",
      apikey: "synthetic-cross-stack-publishable",
      "content-type": "application/json",
      ...headers,
    },
    ...(path === probePath ? { body: "{}" } : {}),
  });
}

test("hosted account admission validates the user then receives a scalar live-session result", async () => {
  let verified = 0;
  const handle = hostedIdpHandler(() => { verified++; });
  const user = handle(request("/auth/v1/user"));
  expect(user.status).toBe(200);
  expect(await user.json()).toEqual({ id: "11111111-1111-4111-8111-111111111111" });
  const live = handle(request());
  expect(live.status).toBe(200);
  expect(await live.json()).toBe(true);
  expect(verified).toBe(1);
});

test("session revocation returns scalar false even while user authentication succeeds", async () => {
  let live = true;
  const handle = hostedIdpHandler(() => {}, () => live);
  expect(await handle(request()).json()).toBe(true);
  live = false;
  expect(handle(request("/auth/v1/user")).status).toBe(200);
  const revoked = handle(request());
  expect(revoked.status).toBe(200);
  expect(await revoked.json()).toBe(false);
});

test("both endpoints reject missing or invalid caller credentials before probing the session", () => {
  let probes = 0, verified = 0;
  const handle = hostedIdpHandler(() => { verified++; }, () => { probes++; return true; });
  for (const path of ["/auth/v1/user", probePath]) {
    for (const headers of [{ authorization: "" }, { authorization: "Bearer invalid" }, { apikey: "" }, { apikey: "invalid" }]) {
      expect(handle(request(path, headers)).status).toBe(401);
    }
  }
  expect(handle(request("/unknown")).status).toBe(401);
  expect(probes).toBe(0);
  expect(verified).toBe(0);
});

test("the production relay verifier admits a live hosted session and rejects its revocation", async () => {
  let live = true;
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0,
    fetch: hostedIdpHandler(() => {}, () => live) });
  const verify = () => verifySupabaseBearer("Bearer synthetic-cross-stack-account", {
    supabaseUrl: server.url.origin,
    publishableKey: "synthetic-cross-stack-publishable",
  });
  try {
    expect(await verify()).toEqual({ ok: true, account: { accountId: "11111111-1111-4111-8111-111111111111" } });
    live = false;
    expect(await verify()).toMatchObject({ ok: false, status: 401, code: "unauthorized" });
  } finally {
    await server.stop(true);
  }
});


test("parallel identity servers bind zero and publish their owned endpoints", async () => {
  const { mkdtempSync, readFileSync, rmSync } = await import("node:fs");
  const { join } = await import("node:path");
  const roots = [0, 1].map(() => mkdtempSync(join(import.meta.dir, "idp-ports-")));
  const servers: ReturnType<typeof startHostedIdp>[] = [];
  try {
    for (const root of roots) servers.push(startHostedIdp(root));
    expect(servers[0].port).not.toBe(servers[1].port);
    for (const [index, server] of servers.entries()) {
      const published = JSON.parse(readFileSync(join(roots[index], "idp-ready"), "utf8"));
      expect(published.port).toBe(server.port);
      expect(published.port).toBeGreaterThan(0);
      const response = await fetch(`http://127.0.0.1:${published.port}/auth/v1/user`, {
        headers: request("/auth/v1/user").headers,
      });
      expect(response.status).toBe(200);
      expect(JSON.parse(readFileSync(join(roots[index], "account-verifications.json"), "utf8")))
        .toEqual({ verified: 1 });
    }
  } finally {
    await Promise.all(servers.map(server => server.stop(true)));
    for (const root of roots) rmSync(root, { recursive: true });
  }
});
