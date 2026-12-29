// SPDX-License-Identifier: MIT
import { readFile, mkdir, lstat } from "node:fs/promises";
import { homedir } from "node:os";
import { isAbsolute, join, resolve } from "node:path";
import { loopback } from "../shared/security";
import type { ConnectorConfig } from "../core/api";
import { CliError, type Arguments } from "./args";

export function defaultPaths(system: boolean, home = homedir()) {
  return {
    config: system ? "/etc/unbound-connector/config.json" : join(home, ".config/unbound-connector/config.json"),
    data: system ? "/var/lib/unbound-connector" : join(home, ".local/share/unbound-connector"),
    unit: system ? "/etc/systemd/system/unbound-connector.service" : join(home, ".config/systemd/user/unbound-connector.service"),
  };
}

/** Fresh installs await the app's pairing command, which supplies routing. */
export function awaitingPairing(config: ConnectorConfig): boolean {
  return !config.e2e && !config.devPlaintext;
}

export function isLoopback(host: string): boolean {
  return host === "::1" || /^127\.(?:\d{1,3}\.){2}\d{1,3}$/.test(host) && host.split(".").every(p => +p <= 255);
}

export function validateConfig(value: unknown, allowRemote: boolean): ConnectorConfig {
  if (!value || typeof value !== "object") throw new CliError("Invalid config: expected an object.", 2);
  const v = value as Record<string, unknown>;
  if (v.autoUpdate !== undefined && typeof v.autoUpdate !== "boolean" ||
      v.releaseBaseUrl !== undefined && (typeof v.releaseBaseUrl !== "string" || !validReleaseBase(v.releaseBaseUrl)))
    throw new CliError("Invalid automatic update settings.", 2, "auto_update_config_invalid");
  const listen = v.listen as Record<string, unknown> | undefined;
  if (Object.keys(v).some(k => !["dataDir", "listen", "logLevel", "e2e", "hermes", "engine", "autoUpdate", "releaseBaseUrl"].includes(k)) ||
      typeof v.dataDir !== "string" || !isAbsolute(v.dataDir) || /[\x00-\x1f\x7f]/.test(v.dataDir) ||
      !listen || typeof listen !== "object" || Object.keys(listen).some(k => !["host", "port"].includes(k)) ||
      typeof listen.host !== "string" || !listen.host || /[\s\x00-\x1f\x7f]/.test(listen.host) ||
      typeof listen.port !== "number" || !Number.isInteger(listen.port) || listen.port < 1 || listen.port > 65535 ||
      v.logLevel !== undefined && !["info", "debug"].includes(v.logLevel as string)) {
    throw new CliError("Invalid config: check dataDir, listen.host, listen.port and logLevel.", 2);
  }
  if (!isLoopback(listen.host) && !allowRemote) throw new CliError("Non-loopback listen refused. Use --allow-remote only on a trusted network.", 2);
  let engine: ConnectorConfig["engine"];
  if (v.engine !== undefined) {
    const e = v.engine as Record<string, unknown>;
    if (!e || typeof e !== "object" || Array.isArray(e) ||
        (e.kind !== "hermes" && e.kind !== "openclaw") ||
        Object.keys(e).sort().join(",") !== (e.kind === "openclaw" ? "gatewayUrl,kind" : "kind")) throw new CliError("Invalid engine settings.", 2, "openclaw_engine_invalid");
    engine = e.kind === "openclaw" ? { kind: "openclaw", gatewayUrl: openclawUrl(e.gatewayUrl) } : { kind: "hermes" };
  }
  let hermes: ConnectorConfig["hermes"];
  if (v.hermes !== undefined) {
    const settings = v.hermes as NonNullable<ConnectorConfig["hermes"]>;
    const path = (value: unknown): value is string => typeof value === "string" && isAbsolute(value) && !/[\x00-\x1f\x7f]/.test(value);
    if (!settings || typeof settings !== "object" || Array.isArray(settings) ||
      Object.keys(settings).some(k => !["home", "profileHomes"].includes(k)) ||
      settings.home !== undefined && !path(settings.home) ||
      settings.profileHomes !== undefined && (!settings.profileHomes || typeof settings.profileHomes !== "object" ||
        Array.isArray(settings.profileHomes) || Object.values(settings.profileHomes).some(value => !path(value))))
      throw new CliError("Invalid Hermes home settings: use absolute home paths.", 2);
    hermes = settings;
  }
  let e2e: ConnectorConfig["e2e"];
  if (v.e2e !== undefined) {
    const settings = v.e2e as NonNullable<ConnectorConfig["e2e"]>;
    if (settings?.hosted) {
      const h = settings.hosted, u = new URL(h.url);
      if (Object.keys(h).sort().join(",") !== "binding,profile,url" || typeof h.profile !== "string" || !/^[a-z0-9][a-z0-9_-]{0,63}$/.test(h.profile) || !/^gw-[A-Za-z0-9_-]{1,80}$/.test(h.binding) || u.protocol !== "wss:" || u.href !== h.url || u.pathname !== "/e2e/v1" || u.search || u.hash || u.username || u.password) throw new CliError("Invalid hosted mailbox settings.", 2);
      if (["port", "tlsKey", "tlsCert"].some(key => key in settings)) throw new CliError("Choose hosted routing or local TLS, not both.", 2);
    }
    if (!settings || typeof settings !== "object" || Object.keys(settings).some(k => !["port", "tlsKey", "tlsCert", "witness", "binding", "hosted"].includes(k)) || !settings.hosted && (typeof settings.port !== "number" || !Number.isInteger(settings.port) || settings.port < 1 || settings.port > 65535 || ![settings.tlsKey, settings.tlsCert].every(p => typeof p === "string" && isAbsolute(p))) || settings.binding !== undefined && !/^gw-[A-Za-z0-9_-]{1,80}$/.test(settings.binding)) throw new CliError("Invalid E2E TLS settings.", 2);
    if (settings.witness && (Object.keys(settings.witness).sort().join(",") !== "publicKey,url" || typeof settings.witness.url !== "string" || !/^[0-9a-f]{64}$/.test(settings.witness.publicKey))) throw new CliError("Invalid witness settings.", 2);
    e2e = settings;
  }
  return { ...(v.autoUpdate === undefined ? {} : { autoUpdate: v.autoUpdate as boolean }), ...(v.releaseBaseUrl === undefined ? {} : { releaseBaseUrl: v.releaseBaseUrl as string }), ...(engine ? { engine } : {}), dataDir: v.dataDir, listen: { host: listen.host, port: listen.port }, ...(e2e ? { e2e } : {}), ...(hermes ? { hermes } : {}),
    ...(v.logLevel === undefined ? {} : { logLevel: v.logLevel as "info" | "debug" }) };
}

export function validReleaseBase(value: string): boolean {
  try {
    const u = new URL(value);
    return (u.protocol === "https:" || u.protocol === "http:" && ["127.0.0.1", "localhost", "[::1]"].includes(u.hostname)) && !u.username && !u.password && !u.search && !u.hash && !/[\s\x00-\x1f\x7f]/.test(value);
  } catch (error) { return false; } // validateConfig reports the invalid channel.
}

export async function loadConfig(args: Arguments, home?: string): Promise<{ config: ConnectorConfig; path: string }> {
  const paths = defaultPaths(args.system, home);
  const path = resolve(args.config ?? paths.config);
  let value: unknown = { dataDir: paths.data, listen: { host: "127.0.0.1", port: 8787 }, logLevel: "info" };
  try { value = JSON.parse(await readFile(path, "utf8")); }
  catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw new CliError("Cannot read config. Check JSON and file access.", 2);
    if (args.config && args.command !== "install") throw new CliError("Config file does not exist.", 2);
  }
  if (!value || typeof value !== "object") throw new CliError("Invalid config object.", 2);
  const merged = { ...value } as Record<string, unknown>;
  if (args.dataDir) merged.dataDir = resolve(args.dataDir);
  if (args.listen) {
    const match = /^(?:\[([^\]]+)\]|([^:]+)):(\d+)$/.exec(args.listen);
    if (!match) throw new CliError("Use --listen HOST:PORT or [::1]:PORT.", 2);
    merged.listen = { host: match[1] ?? match[2], port: Number(match[3]) };
  }
  if (args.engine === "openclaw") {
    const settings = await openclawSettings(home, { skipAuth: true, skipPort: !!args.openclawUrl });
    merged.engine = { kind: "openclaw", gatewayUrl: openclawUrl(args.openclawUrl ?? `ws://127.0.0.1:${settings.port}`) };
  } else if (args.engine === "hermes") {
    // Omit the default to preserve existing Hermes configs and unit rendering.
    delete merged.engine;
  }
  const validated = validateConfig(merged, args.allowRemote);
  if (args.bootPair && !validated.e2e?.hosted || args.devPlaintext && validated.e2e?.hosted) throw new CliError("Boot pairing requires a hosted encrypted mailbox.", 2);
  return { config: { ...validated, ...(args.devPlaintext ? { devPlaintext: true } : {}), ...(args.bootPair ? { bootPairFile: resolve(args.bootPair) } : {}) }, path };
}

export async function privateDirectory(path: string, allowedOwner = process.getuid?.()): Promise<void> {
  await mkdir(path, { recursive: true, mode: 0o700 });
  const info = await lstat(path);
  if (!info.isDirectory() || info.isSymbolicLink() || (info.mode & 0o077) !== 0 ||
      typeof process.getuid === "function" && info.uid !== allowedOwner) {
    throw new CliError("Data directory must be owned by this user with mode 0700. Fix its owner and permissions.");
  }
}

/** No URL credentials, DNS resolution, query tickets or non-loopback traffic. */
export function openclawUrl(value: unknown): string {
  try {
    if (typeof value !== "string" || /[\s\x00-\x1f\x7f]/.test(value)) throw Error("invalid_url");
    const u = new URL(value);
    if (u.protocol !== "ws:" || !loopback(u.hostname.replace(/^\[|\]$/g, "")) || u.username || u.password || u.search || u.hash) throw Error("invalid_url");
    return u.href;
  } catch (error) { throw new CliError("OpenClaw URL must be ws:// with a loopback IP and no credentials, query or fragment.", 2, "openclaw_url_invalid"); }
}

export async function openclawSettings(home = homedir(), options: { skipPort?: boolean; skipAuth?: boolean } = {}): Promise<{ port: number; auth?: { name: string; value: string } }> {
  if (options.skipPort && options.skipAuth) return { port: 18789 };
  const path = process.env.OPENCLAW_CONFIG_PATH || join(process.env.OPENCLAW_STATE_DIR || join(home, ".openclaw"), "openclaw.json");
  let text: string;
  try { text = await readFile(path, "utf8"); }
  catch (error) {
    if (["ENOENT", "EACCES", "EPERM"].includes((error as NodeJS.ErrnoException).code ?? "")) return { port: 18789 };
    throw new CliError("OpenClaw config read failed.", 2, "openclaw_config_read_failed");
  }
  let value: any;
  try { value = Bun.JSON5.parse(text); }
  catch (error) { throw new CliError("OpenClaw config is invalid JSON5. Check its syntax.", 2, "openclaw_config_invalid"); }
  const port = options.skipPort ? 18789 : value?.gateway?.port ?? 18789;
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new CliError("Invalid OpenClaw Gateway port.", 2, "openclaw_port_invalid");
  if (options.skipAuth) return { port };
  const auth = value?.gateway?.auth;
  const name = auth?.mode === "password" ? "UNBOUND_OPENCLAW_PASSWORD" : "UNBOUND_OPENCLAW_TOKEN";
  const secret = auth?.mode === "password" ? auth.password : auth?.token;
  if (secret !== undefined && typeof secret !== "string") throw new CliError("Unsupported OpenClaw auth value; supply --openclaw-token-file.", 2, "openclaw_auth_unsupported");
  return { port, ...(secret ? { auth: { name, value: secret } } : {}) };
}
