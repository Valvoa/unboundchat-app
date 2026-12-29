// SPDX-License-Identifier: MIT
import { writeFileSync, renameSync } from "node:fs";
import { join } from "node:path";
export function hostedIdpHandler(onVerified: () => void, sessionLive = () => true) {
  return (request: Request): Response => {
    if (request.headers.get("authorization") !== "Bearer synthetic-cross-stack-account" || request.headers.get("apikey") !== "synthetic-cross-stack-publishable") return new Response(null, { status: 401 });
    const path = new URL(request.url).pathname;
    if (path === "/rest/v1/rpc/is_own_auth_session_live") {
      // 20260929120000_device_session_management.sql exempts this probe from
      // the live-session pre-request hook: revoked sessions return false.
      // Each hosted world starts with one live synthetic account session.
      return Response.json(sessionLive());
    }
    if (path !== "/auth/v1/user") return new Response(null, { status: 401 });
    onVerified();
    return Response.json({ id: "11111111-1111-4111-8111-111111111111" });
  };
}

export function startHostedIdp(root: string, port = 0) {
  let verified = 0;
  const server = Bun.serve({ hostname: "127.0.0.1", port: Number(port), fetch: hostedIdpHandler(() => {
    verified++;
    writeFileSync(join(root, "account-verifications.json"), JSON.stringify({ verified }), { mode: 0o600 });
  }) });
  writeFileSync(join(root, "idp-ready.new"), JSON.stringify({ port: server.port }), { mode: 0o600 });
  renameSync(join(root, "idp-ready.new"), join(root, "idp-ready"));
  return server;
}

if (import.meta.main) {
  const [root, port] = process.argv.slice(2);
  if (!root || !port) throw Error("harness_inputs_missing");
  const server = startHostedIdp(root, Number(port));
  process.on("SIGTERM", () => { void server.stop(true).then(() => process.exit(0)); });
}
