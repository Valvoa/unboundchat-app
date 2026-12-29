// SPDX-License-Identifier: MIT
import { hermesRestartHint, hermesServiceHint } from "./hermes-gateway";
import { warnUserLinger } from "./linger";
import { resolveHermesBinary, HERMES_NOT_FOUND } from "../core/hermes-binary";
import { VERSION } from "../version";
import { Database } from "bun:sqlite";
import { ENROLLMENT_UNKNOWN_MESSAGE, HOSTED_BINDING_REMOVED_MESSAGE } from "../e2e/hosted-runtime";
import { existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { createSecureContext } from "node:tls";
import { lstat, readFile, statfs } from "node:fs/promises";
import { createConnection, createServer } from "node:net";
import type { BindingStatus, ConnectorConfig } from "../core/api";
import { awaitingPairing, isLoopback, openclawUrl } from "./config";
import { liveStatus } from "./control";
import { hostedWitness, witnessStatus } from "../e2e/hosted-witness";
import type { Execute } from "./install";
import { autoUpdateAdvice, autoUpdateStatus } from "./auto-update";
import { defaultPaths } from "./config";

/** Status comes from the private owner control socket, not telemetry. */
export function openclawApprovalCommand(binding: BindingStatus & { readonly openclawApprovalRequestId?: unknown }): string | null {
  const id = binding.openclawApprovalRequestId;
  return binding.kind === "openclaw" && binding.openclawState === "pairing_pending" && typeof id === "string" && /^[0-9A-Za-z_-]{1,128}$/.test(id)
    ? `openclaw devices approve ${id}` : null;
}

export async function doctor(config: ConnectorConfig, out: (s: string) => void,
  which: ((name: string) => string | null) | undefined, run: Execute, configPath?: string, home?: string, system = false): Promise<number> {
  out(`Unbound Connector ${VERSION}`);
  let failed = false;
  const check = (level: "OK" | "WARN" | "FAIL", name: string, advice: string) => {
    if (level === "FAIL") failed = true;
    out(`${level} ${name}: ${advice}`);
  };
  check("OK", "config", "Config is valid.");
  if (system) {
    const updates = await autoUpdateStatus(config, "/usr/local/bin/unbound-connector", defaultPaths(true).unit);
    const advice = autoUpdateAdvice(updates, true);
    if (advice) out(advice);
  }
  if (process.platform === "linux" && !system) await warnUserLinger(run, out);
  let status: Awaited<ReturnType<typeof liveStatus>> = null;
  try { status = await liveStatus(config.dataDir); }
  catch { check("WARN", "service", "Status is unavailable. Check the service journal."); }
  const waiting = awaitingPairing(config) && !status;
  if (waiting) check("WARN", "pairing", "connector_not_paired: not paired yet. Now tap Pair this device in the app. The service stays disabled until pairing or E2E routing is configured.");
  else if (awaitingPairing(config)) check("FAIL", "e2e", "e2e_tls_required: serve cannot start without E2E routing. Local TLS is explicit configuration: e2e.port, e2e.tlsKey and e2e.tlsCert. See https://unboundchat.net/connector/docs/e2e.md.");
  if (config.devPlaintext) check("WARN", "routing", "Development plaintext mode is enabled; app E2E pairing is unavailable.");
  else if (config.e2e?.hosted) {
    check("OK", "routing", "Hosted mailbox routing; no local TLS listener or certificate is needed.");
    check("OK", "hosted-console", "App-reserved manual pairing is available through pair --code. No SAS comparison is required.");
    // Inspect only public record presence, never decrypt secrets or create a DB.
    const path = join(config.dataDir, "delivery.sqlite");
    let db: Database | undefined;
    try {
      const admitted = existsSync(path) && !!(db = new Database(path, { readonly: true })).query("SELECT 1 FROM e2e_state WHERE binding=? AND kind='boot_pair' LIMIT 1").get(config.e2e.hosted.binding);
      const inputPath = config.bootPairFile ?? join(config.dataDir, "boot-pair.json");
      const input = existsSync(inputPath) ? await lstat(inputPath) : null;
      const pending = input?.isFile() && !input.isSymbolicLink() && !(input.mode & 0o077) && input.uid === process.getuid?.();
      check(admitted ? "OK" : pending ? "WARN" : "FAIL", "hosted-pairing", admitted ? "Protected boot pairing state exists. Live pairing state requires a running service." : pending ? "Pending private boot input. Start the installed service to import it; the app waits for verification." : "boot_input_required: no app-reserved boot pairing input or protected state. Use pair --code with a fresh command from the app.");
    } catch (error) {
      check("FAIL", "hosted-pairing", "boot_state_unavailable: cannot inspect boot admission. Check data directory access and the service journal.");
    } finally { db?.close(); }
  } else if (config.e2e) {
    try {
      createSecureContext({ key: await readFile(config.e2e.tlsKey), cert: await readFile(config.e2e.tlsCert) });
      check("OK", "e2e-tls", "Local TLS material is readable and parses. The app must trust the certificate and reach the published endpoint; this check does not prove either.");
    } catch (error) {
      check("FAIL", "e2e-tls", "e2e_tls_unavailable: cannot read or parse the configured TLS key/certificate. Fix paths, permissions and matching PEM material before starting serve.");
    }
  }
  if (config.e2e && hostedWitness(config)) check("OK", "witness", witnessStatus(config));
  else if (config.e2e) check("WARN", "witness", "Set e2e.witness.url and its publicKey. Pairing/history remain available; secure actions wait for this separate service.");
  try {
    const info = await lstat(config.dataDir);
    const privateDir = info.isDirectory() && !info.isSymbolicLink() && (info.mode & 0o077) === 0 && info.uid === process.getuid?.();
    check(privateDir ? "OK" : "FAIL", "data-dir", privateDir ? "Owned private directory." : "Set owner to the service user and chmod 0700 on the data directory.");
  } catch { check("FAIL", "data-dir", "Create the data directory as the service user with mode 0700."); }
  // Linux exposes all listeners, including a wildcard socket on another interface.
  let unsafe = false, occupied = false, inspected = false;
  if (process.platform === "linux") {
    try {
      for (const table of ["/proc/net/tcp", "/proc/net/tcp6"]) {
        const rows = (await readFile(table, "utf8")).trim().split("\n").slice(1);
        for (const row of rows) {
          const fields = row.trim().split(/\s+/);
          const [address, port] = (fields[1] ?? "").split(":");
          if (fields[3] !== "0A" || parseInt(port ?? "", 16) !== config.listen.port) continue;
          occupied = true;
          if (!address || !(address.length === 8 && address.endsWith("7F") || address === "00000000000000000000000001000000")) unsafe = true;
        }
      }
      inspected = true;
    } catch { check("WARN", "listeners", "Cannot inspect all listeners. Check the port with ss -lnt or lsof -i."); }
  }
  if (unsafe) check("FAIL", "port", "A non-loopback listener uses this port. Bind it to 127.0.0.1 or ::1.");
  else if (!isLoopback(config.listen.host)) check("WARN", "port", "Remote listening is enabled. Restrict access to a trusted network.");
  else if (status) check("OK", "port", "Connector is running on loopback.");
  else if (occupied) check("WARN", "port", "Port is in use on loopback. Check for another service before starting.");
  else {
    const free = await new Promise<boolean>(resolve => {
      const server = createServer();
      server.once("error", () => resolve(false));
      server.listen({ host: config.listen.host, port: config.listen.port, exclusive: true }, () => server.close(() => resolve(true)));
    });
    check(free ? "OK" : "WARN", "port", free ? `Configured loopback port is free.${inspected ? "" : " Other interfaces were not inspected."}` : "Port is in use. Check its bind address with ss -lnt or lsof -i.");
  }
  if (!inspected && process.platform !== "linux") check("WARN", "listeners", "Check all interfaces with lsof -i; only the configured loopback port was probed.");
  let savedEngines: { gateway_url: string | null }[] = [];
  if (!status && existsSync(join(config.dataDir, "delivery.sqlite"))) {
    let db: Database | undefined;
    try {
      db = new Database(join(config.dataDir, "delivery.sqlite"), { readonly: true });
      savedEngines = db.query<{ gateway_url: string | null }, []>("SELECT e.gateway_url FROM bindings b LEFT JOIN binding_engines e ON e.binding_id=b.id").all();
    } catch (error) { check("WARN", "engines", "engine_metadata_unavailable: cannot inspect stored binding kinds."); }
    finally { db?.close(); }
  }
  const knownKinds = status?.bindings.map(b => b.kind ?? "hermes") ?? savedEngines.map(b => b.gateway_url ? "openclaw" : "hermes");
  const openclawOnly = !knownKinds.includes("hermes") && (config.engine?.kind === "openclaw" || knownKinds.length > 0 && knownKinds.every(k => k === "openclaw"));
  const targets = config.engine?.kind === "openclaw" ? [config.engine.gatewayUrl] : savedEngines.flatMap(b => b.gateway_url ? [b.gateway_url] : []);
  if (targets.length) {
    let configured = !!(process.env.UNBOUND_OPENCLAW_TOKEN || process.env.UNBOUND_OPENCLAW_PASSWORD);
    if (!configured) {
      const envPath = configPath ? join(dirname(configPath), "openclaw.env") : undefined;
      if (envPath) {
        try {
          const info = await lstat(envPath);
          if (!info.isFile() || info.isSymbolicLink() || info.mode & 0o077) check("FAIL", "openclaw-auth", "openclaw_auth_permissions: set the environment file mode to 0600.");
          else configured = (await readFile(envPath, "utf8")).split(/\r?\n/).some(line => {
            const assignment = /^UNBOUND_OPENCLAW_(?:TOKEN|PASSWORD)=(.*)$/.exec(line.trim());
            const value = assignment?.[1]?.trim();
            return !!value && value !== '""' && value !== "''";
          });
        } catch (error) {
          if ((error as NodeJS.ErrnoException).code !== "ENOENT") check("WARN", "openclaw-auth", "openclaw_auth_unreadable: cannot inspect the private environment file.");
        }
      }
    }
    check(configured ? "OK" : "WARN", "openclaw-auth", configured ? "Auth configured: yes." : "Auth configured: no. Add UNBOUND_OPENCLAW_TOKEN or UNBOUND_OPENCLAW_PASSWORD to openclaw.env (0600), then restart the service.");
    for (const target of new Set(targets)) {
      let url: URL;
      try { url = new URL(openclawUrl(target)); }
      catch (error) { check("FAIL", "openclaw-gateway", "openclaw_url_invalid: stored Gateway URL is unsafe."); continue; }
      const reachability = await new Promise<"reachable" | "unreachable" | "timedOut">((resolve) => {
        const socket = createConnection({ host: url.hostname.replace(/^\[|\]$/g, ""), port: Number(url.port || 80) });
        const done = (state: "reachable" | "unreachable" | "timedOut") => { socket.destroy(); resolve(state); };
        socket.setTimeout(2000);
        socket.once("connect", () => done("reachable"));
        socket.once("error", () => done("unreachable"));
        socket.once("timeout", () => done("timedOut"));
      });
      check(reachability === "reachable" ? "OK" : "WARN", "openclaw-gateway", reachability === "timedOut" ? "openclaw_gateway_timed_out: TCP reachability is unknown." : `openclaw_gateway_${reachability}: Gateway TCP ${reachability}; protocol readiness requires live binding status.`);
    }
  }
  if (!openclawOnly) {
    const hermes = status?.hermesBinary !== undefined ? status.hermesBinary : resolveHermesBinary({ which, home, log: code => out(JSON.stringify({ code })) });
    if (!hermes) check("WARN", "hermes", HERMES_NOT_FOUND);
    else {
      check("OK", "hermes-path", hermes.replace(/[\x00-\x1f\x7f-\x9f]/g, "?"));
      try {
        const version = await run([hermes, "--version"]);
        const number = version.stdout.match(/\b\d+\.\d+(?:\.\d+)?(?:[-+][\w.]+)?\b/)?.[0];
        check(version.code === 0 && number ? "OK" : "WARN", "hermes", number && version.code === 0 ? `Version ${number}.` : "Version could not be read. Run hermes --version.");
      } catch { check("WARN", "hermes", "Hermes could not start. Check its PATH and install."); }
      const profiles = status ? status.bindings.filter(b => b.kind !== "openclaw").map(b => b.profile) : [config.e2e?.hosted?.profile ?? "default"];
      for (const profile of new Set(profiles)) {
        const hint = await hermesServiceHint(profile, hermes, run, (code, fields) => out(JSON.stringify({ code, ...fields })));
        if (hint) check("WARN", "hermes-service", hint);
      }
    }
  }
  if (status) {
    if (!status.bindings.length) check("WARN", "bindings", "No profiles. Run bindings add <profile>.");
    for (const [index, b] of status.bindings.entries()) {
      if (b.pairing) {
        if (b.pairing.state === "enrollment_unknown") check("WARN", `enrollment-${index + 1}`, ENROLLMENT_UNKNOWN_MESSAGE);
        if (b.pairing.state === "removed") check("WARN", `mailbox-${index + 1}`, HOSTED_BINDING_REMOVED_MESSAGE);
        check(b.pairing.state === "paired" ? "OK" : "WARN", `pairing-${index + 1}`, `State: ${b.pairing.state}; witness: ${b.pairing.witness}.`);
        for (const fingerprint of b.pairing.devices) check("OK", `device-${index + 1}`, fingerprint);
      }
      if (b.kind === "openclaw") {
        if (b.openclawAuthConfigured !== undefined) check(b.openclawAuthConfigured ? "OK" : "WARN", `openclaw-auth-${index + 1}`, `Auth configured: ${b.openclawAuthConfigured ? "yes" : "no"}.`);
        if (b.openclawReachability) check(b.openclawReachability === "reachable" ? "OK" : "WARN", `openclaw-gateway-${index + 1}`, `Gateway reachability: ${b.openclawReachability}.`);
        const state = b.openclawState ?? "disconnected";
        check(state === "connected" ? "OK" : "WARN", `binding-${index + 1}`, state === "pairing_pending"
          ? (openclawApprovalCommand(b) ? `OpenClaw pairing pending. Run ${openclawApprovalCommand(b)}.` : "OpenClaw pairing pending; waiting for this connector’s request ID.")
          : `OpenClaw ${state}.`);
      } else check(b.hermesConnected ? "OK" : "WARN", `binding-${index + 1}`, b.hermesConnected ? "Hermes is connected." : "Hermes is disconnected. Enroll the profile and restart its gateway.");
      const hint = await hermesRestartHint(b, status.hermesBinary !== undefined ? status.hermesBinary : resolveHermesBinary({ which, home }), run, (code, fields) => out(JSON.stringify({ code, ...fields })));
      if (hint) check("WARN", `hermes-restart-${index + 1}`, hint);
      if (!b.mcpUrl) { check("WARN", `mcp-${index + 1}`, "MCP endpoint is not running. Restart serve."); continue; }
      let store: Database | undefined;
      try {
        const url = new URL(b.mcpUrl);
        if (url.protocol !== "http:" || url.hostname !== "127.0.0.1" || url.pathname !== "/mcp/phone" || url.username || url.password || url.search || url.hash) throw new Error("unsafe_endpoint");
        // Doctor is also the updater's preflight. Opening the runtime stores
        // here could migrate data or mint a token before binary publication.
        store = new Database(join(config.dataDir, "delivery.sqlite"), { readonly: true });
        const token = store.query<{ token: string }, [string]>("SELECT token FROM phone_mcp_config WHERE binding_id=?").get(b.id)?.token;
        if (!token) throw new Error("doctor_mcp_token_missing");
        const response = await fetch(url, { method: "POST", redirect: "error", signal: AbortSignal.timeout(2000),
          headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
          body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "connector-doctor", version: "0" } } }),
        });
        const reply = await response.json() as { result?: unknown };
        check(response.ok && !!reply.result ? "OK" : "FAIL", `mcp-${index + 1}`, response.ok && reply.result ? "MCP endpoint is reachable." : "MCP endpoint rejected the probe. Restart serve and export its config again.");
      } catch (error) {
        check("FAIL", `mcp-${index + 1}`, error instanceof Error && error.name === "TimeoutError" ? "MCP probe timed out; reachability is unknown." : "MCP endpoint is unreachable. Restart serve.");
      } finally { store?.close(); }
    }
  } else check("WARN", "bindings", waiting ? "Not paired yet; finish pairing in the app." : "Connection states are unknown while the service is stopped. Start serve.");
  try {
    const disk = await statfs(config.dataDir, { bigint: true });
    const enough = disk.bavail * disk.bsize >= 100n * 1024n * 1024n;
    check(enough ? "OK" : "WARN", "disk", enough ? "At least 100 MiB is free." : "Less than 100 MiB is free. Free disk space.");
  } catch { check("WARN", "disk", "Cannot read free space. Check df for the data directory."); }
  try {
    const clock = await run(["timedatectl", "show", "--property=NTPSynchronized", "--value"]);
    check(clock.code === 0 && clock.stdout.trim() === "yes" ? "OK" : "WARN", "clock", clock.code === 0 && clock.stdout.trim() === "yes" ? "OS reports a synchronized clock." : "Clock skew is unknown. Enable time sync; skew may break enrollment.");
  } catch { check("WARN", "clock", "Clock skew is unknown. Enable OS time sync; no remote clock was queried."); }
  return failed ? 3 : 0;
}
