// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { chmod, copyFile, lstat, mkdir, mkdtemp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmdirSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { checkVersion, updateInstalled, verifyBinary, verifyRelease } from "../../src/cli/update";
import { CliError, parseArgs } from "../../src/cli/args";
import { defaultPaths } from "../../src/cli/config";
import { renderUnit, type Execute } from "../../src/cli/install";
import { classifyUpdateFailure, type UpdateFailureDiagnostic } from "../../src/cli/update-failure";
import { freePort } from "../support/ports";
import { binary, runtimeFixture } from "./update-runtime-fixture";
import { runCli } from "../../src/cli/main";
import { createServer, type AddressInfo } from "node:net";

// Ephemeral TEST key only. No production signing material is read.
const keys = generateKeyPairSync("ed25519");
const pem = keys.publicKey.export({ type: "spki", format: "pem" }).toString();
function release(version: string, binary: Buffer) {
  const sha256 = createHash("sha256").update(binary).digest("hex");
  const bytes = Buffer.from('{\n  "version": "' + version + '",\n  "hermesMinVersion": "0.22.2",\n  "createdAt": "2026-10-29T00:00:00Z",\n  "artifacts": [\n' +
    ["x64", "arm64"].map(arch => `    {"name":"unbound-connector-linux-${arch}","sha256":"${sha256}","size":${binary.length}}`).join(",\n") + '\n  ]\n}\n');
  return { bytes, signature: sign(null, bytes, keys.privateKey), sha256, size: binary.length };
}
const artifact = `unbound-connector-linux-${process.arch === "arm64" ? "arm64" : "x64"}`;

test("fixture ports are all different and outside the range the system assigns from", async () => {
  const path = "/proc/sys/net/ipv4/ip_local_port_range";
  const [low, high] = (existsSync(path) ? readFileSync(path, "utf8") : "32768 65535").trim().split(/\s+/).map(Number);
  const ports: number[] = [];
  for (let call = 0; call < 200; call++) ports.push(await freePort());
  expect(new Set(ports).size).toBe(200);
  expect(ports.filter(port => port < 10000 || port > 32767 || (port >= low! && port <= high!))).toEqual([]);
});

test("a fixture port in use on another address is passed over; without a free one the pick fails", async () => {
  const free = await freePort();
  const holder = createServer();
  await new Promise<void>((resolve, reject) => { holder.once("error", reject); holder.listen({ host: "0.0.0.0", port: 0, exclusive: true }, resolve); });
  try {
    const taken = (holder.address() as AddressInfo).port;
    expect(await freePort([taken, free])).toBe(free);
    await expect(freePort([taken])).rejects.toThrow("test_port_unavailable");
  } finally { await new Promise<void>(resolve => holder.close(() => resolve())); }
});

test("release verifies exact installer format; rejects bad signatures, wrong keys, versions, hashes and sizes", () => {
  const binary = Buffer.from("fixture"), r = release("0.2.20", binary);
  expect(verifyRelease(r.bytes, r.signature, pem, "0.2.20", artifact).sha256).toBe(r.sha256);
  const wrong = generateKeyPairSync("ed25519").publicKey.export({ type: "spki", format: "pem" }).toString();
  for (const action of [
    () => verifyRelease(r.bytes, Buffer.alloc(64), pem, "0.2.20", artifact),
    () => verifyRelease(r.bytes, r.signature, wrong, "0.2.20", artifact),
    () => verifyRelease(r.bytes, r.signature, pem, "0.2.21", artifact),
    () => verifyRelease(Buffer.from("invalid json"), r.signature, pem, "0.2.20", artifact),
    () => verifyBinary(Buffer.from("changed"), r),
    () => verifyBinary(binary, { ...r, size: 999 }),
  ]) expect(action).toThrow();
});

test("downgrade requires both explicit version and allow flag; versions compare numerically without overflow", () => {
  expect(() => checkVersion("0.2.19", "0.2.20", false, false)).not.toThrow();
  expect(() => checkVersion("0.2.19", "0.10.0", false, false)).not.toThrow();
  expect(() => checkVersion("0.2.19", "0.2.19", false, false)).not.toThrow();
  for (const [explicit, allow] of [[false, false], [false, true], [true, false]]) expect(() => checkVersion("0.2.19", "0.2.18", explicit!, allow!)).toThrow("update_downgrade_refused");
  expect(() => checkVersion("0.2.19", "0.2.18", true, true)).not.toThrow();
  expect(() => checkVersion("9999999999999999999999999.0.0", "9999999999999999999999998.0.0", false, false)).toThrow();
  expect(parseArgs(["--version"]).command).toBe("version");
  expect(parseArgs(["update", "--version", "0.2.20"]).releaseVersion).toBe("0.2.20");
  for (const args of [["update", "--allow-downgrade"], ["update", "--version", "01.2.3"], ["serve", "--version", "1.2.3"]]) expect(() => parseArgs(args)).toThrow();
});

async function fixture(options: { failure?: "restart" | "health" | "rollback" | "hash" | "signature" | "version" | "download" | "restart_timeout" | "health_timeout" | "doctor" | "candidate_doctor" | "installed_version"; version?: string; system?: boolean; hosted?: boolean; dollarPath?: boolean; pointer?: "unsigned" | "invalid" | "old" | "same"; issuedAt?: string; floorIssuedAt?: string } = {}) {
  const runtime = await runtimeFixture({ hosted: options.hosted !== false, system: !!options.system, version: options.version ?? "0.2.20", dollarPath: !!options.dollarPath });
  const { root, target, config, unit, oldBinary, configData } = runtime;
  let newBinary = runtime.newBinary, beforeBinary = oldBinary;
  let releaseData = release(options.version ?? "0.2.20", newBinary);
  await writeFile(target + ".release-public.pem", pem, { mode: 0o644 });
  let pointer = Buffer.from(JSON.stringify({ version: options.pointer === "same" ? "0.2.19" : options.version ?? "0.2.20", issuedAt: options.issuedAt ?? (options.pointer === "old" ? "2026-10-27T00:00:00.000Z" : "2026-10-29T00:00:00.000Z") }));
  await writeFile(target + ".release-latest.json", JSON.stringify({ version: "0.2.19", issuedAt: options.floorIssuedAt ?? "2026-10-28T00:00:00.000Z" }), { mode: 0o644 });
  const lines: string[] = [], calls: string[][] = [], requests: string[] = [];
  let restarts = 0, runningNew = false;
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch(request) {
    const path = new URL(request.url).pathname; requests.push(path);
    if (options.failure === "download") return new Response("unavailable", { status: 503 });
    if (path === "/latest.json") return new Response(pointer);
    if (path === "/latest.json.sig") return options.pointer === "unsigned" ? new Response(null, { status: 404 }) : new Response(options.pointer === "invalid" ? Buffer.alloc(64) : sign(null, pointer, keys.privateKey));
    if (path.endsWith("manifest.json.sig")) return new Response(options.failure === "signature" ? Buffer.alloc(64) : releaseData.signature);
    if (path.endsWith("manifest.json")) return new Response(releaseData.bytes);
    return new Response(options.failure === "hash" ? Buffer.alloc(newBinary.length) : newBinary);
  } });
  runtime.onClose(() => { server.stop(true); });
  const run: Execute = async argv => {
    calls.push([...argv]);
    if (argv[0] === "systemctl") {
      if (argv.includes("--property=FragmentPath")) return { code: 0, stdout: unit };
      if (argv.includes("--property=NeedDaemonReload")) return { code: 0, stdout: "no" };
      if (argv.includes("restart")) {
        restarts++;
        // Atomic rename must preserve the inode of the still-readable backup.
        const live = await readFile(target);
        runningNew = live.equals(newBinary);
        if (runningNew) expect(await readFile(target + ".update-previous")).toEqual(beforeBinary);
        if (runningNew && options.failure === "restart_timeout") return { code: 1, stdout: "", timedOut: true };
        if (options.failure === "rollback" || runningNew && options.failure === "restart") return { code: 1, stdout: "" };
      }
      if (argv.includes("is-active") && runningNew && options.failure === "health_timeout") return { code: 1, stdout: "", timedOut: true };
      if (argv.includes("is-active") && runningNew && options.failure === "health") return { code: 1, stdout: "" };
      return runtime.run(argv);
    }
    const args = argv;
    if (args[1] === "doctor" && (options.failure === "doctor" || options.failure === "candidate_doctor" && args[0]?.includes(".unbound-update-"))) return { code: 1, stdout: "FAIL mcp-1: private-doctor-sentinel\n" };
    if (options.failure === "installed_version" && args[1] === "version") return { code: 0, stdout: "unbound-connector 0.2.99" };
    if (options.failure === "version" && args[1] === "version" && args[0] !== target) return { code: 0, stdout: "wrong" };
    return runtime.run(args);
  };
  return { root, target, config, unit, oldBinary, get newBinary() { return newBinary; }, configData, lines, calls, requests, run, stop: runtime.stop,
    restarts: () => restarts,
    async publish(version: string) {
      newBinary = await binary(version); releaseData = release(version, newBinary);
      pointer = Buffer.from(JSON.stringify({ version, issuedAt: "2026-10-30T00:00:00.000Z" }));
    },
    update(extra = {}) { return runtime.trackUpdate(async () => { beforeBinary = await readFile(target); return updateInstalled({ target, config, unit, system: !!options.system, out: line => lines.push(line), run, base: `http://127.0.0.1:${server.port}`, healthAttempts: 1, ...extra }); }); },
    async preserved() {
      expect(await readFile(config, "utf8")).toBe(JSON.stringify(configData));
      await runtime.preserved();
      expect(lines.join("\n")).not.toContain("mailbox.invalid");
    },
    async close() { await runtime.close(); },
  };
}

for (const kind of ["wrapper", "runtime"] as const) for (const failure of [false, true]) test(`fixture close waits for an in-flight update (${kind}, failure=${failure})`, async () => {
  const f = kind === "wrapper" ? await fixture() : await runtimeFixture({ hosted: true });
  let release!: () => void, entered!: () => void;
  const barrier = new Promise<void>(resolve => { release = resolve; });
  const started = new Promise<void>(resolve => { entered = resolve; });
  const run: Execute = async argv => {
    entered(); await barrier;
    if (failure && argv.includes("doctor")) return { code: 1, stdout: "" };
    return f.run(argv);
  };
  const action = f.update({ run });
  // Observe rejection immediately, even when cleanup starts before the caller
  // resumes awaiting the update (as happens when Bun times out a test).
  const outcome = Promise.allSettled([action]);
  let closing: Promise<void> | undefined;
  try {
    await started;
    closing = f.close();
    expect(await Promise.race([closing.then(() => "closed"), Bun.sleep(100).then(() => "waiting")])).toBe("waiting");
    expect(existsSync(f.target)).toBe(true);
    release();
    const [result] = await outcome;
    expect(result!.status).toBe(failure ? "rejected" : "fulfilled");
    if (result!.status === "rejected") expect(result!.reason).toHaveProperty("errorCode", "update_doctor_failed");
    else expect(f.lines.join()).toContain("connector_update_operation_ok");
    await closing;
    expect(existsSync(f.root)).toBe(false);
  } finally { release(); await outcome; await closing; await f.close(); }
}, 30000);

// CI retains only the failure text of a real runtime case. Rebuild it from the
// updater's own structured events, keeping finite names and codes only: never
// doctor output, exception text, paths, URLs or other free-form values.
function updateFailureSummary(lines: readonly string[]) {
  const events = lines.flatMap(line => {
    try { const value = JSON.parse(line); return typeof value?.code === "string" ? [value as { code: string; errorCode?: unknown }] : []; }
    catch { return []; }
  });
  const started = new Set(events.flatMap(e => /^connector_update_([a-z_]+)_started$/.exec(e.code)?.[1] ?? []));
  // The first failed stage is where the failure began; enclosing stages follow.
  let stage = "unknown", error = "unknown";
  for (const e of events) {
    const name = /^connector_update_([a-z_]+)_(?:failed|timed_out)$/.exec(e.code)?.[1];
    if (!name || !started.has(name)) continue;
    stage = name;
    if (typeof e.errorCode === "string" && /^update_[a-z_]{1,64}$/.test(e.errorCode)) error = e.errorCode;
    break;
  }
  const checks = [...new Set(events.flatMap(e => e.code === "connector_update_doctor_check_failed" && typeof e.errorCode === "string" && /^update_doctor_[a-z_]{1,32}$/.test(e.errorCode) ? [e.errorCode] : []))];
  const doctor = error === "update_doctor_failed" ? ` doctor_check=${checks.length ? checks.join(",") : "unclassified"}` : "";
  return `real runtime update failed: stage=${stage} error=${error}${doctor}`;
}

type ReportedExtra = { run?: Execute; out?: (line: string) => void };
async function reportedUpdate(f: { update(extra?: ReportedExtra): Promise<void>; lines: string[] }, extra: ReportedExtra = {}) {
  try { await f.update(extra); }
  catch (error) { throw new Error(updateFailureSummary(f.lines), { cause: error }); }
}

for (const hosted of [true, false]) for (const system of [false, true]) test.skipIf(system && process.getuid?.() !== 0)(`real runtime update keeps ${hosted ? "hosted" : "self-hosted"} pairing (${system ? "system; skipped unless root: runuser requires root" : "user"})`, async () => {
  const f = await runtimeFixture({ hosted, system });
  try {
    const before = await lstat(f.target);
    await reportedUpdate(f);
    expect(await readFile(f.target)).toEqual(f.newBinary);
    expect((await lstat(f.target)).ino).not.toBe(before.ino);
    expect((await lstat(f.target)).mode & 0o777).toBe(0o755);
    expect(f.restarts()).toBe(1);
    expect(f.lines.join("\n")).toContain("connector_update_health_ok");
    expect((await readdir(f.root)).filter(n => n.includes("update") && !["unbound-connector-update.service", "unbound-connector-update.timer", "unbound-connector.update-result.json", "unbound-connector.update-lock"].includes(n))).toEqual([]);
    await f.preserved();
  } finally { await f.close(); }
}, 30000);

test("real runtime update failure reports only its stage and doctor check", async () => {
  const f = await runtimeFixture({ hosted: false });
  // Synthetic secret-like markers; none may reach the retained failure text.
  const markers = ["/sentinel-private/path", "https://sentinel.invalid/x?token=1", "sk-sentinel-0123456789", "-----BEGIN SENTINEL KEY-----", "--sentinel-arg", "gw-byoc-sentinel"];
  const noise = markers.join(" ");
  try {
    for (const [stdout, check] of [
      [`OK config: ${noise}\nFAIL mcp-1: ${noise}\n`, "update_doctor_mcp"],
      [`FAIL unknown-check: ${noise}\nFAIL ${noise}\n`, "unclassified"],
      ["", "unclassified"],
    ] as const) {
      f.lines.length = 0;
      const run: Execute = async argv => argv.includes("doctor") ? { code: 1, stdout } : f.run(argv);
      const failure = await reportedUpdate(f, { run }).then(() => undefined, (error: unknown) => error);
      expect(failure).toBeInstanceOf(Error);
      expect((failure as Error).message).toBe(`real runtime update failed: stage=health_before error=update_doctor_failed doctor_check=${check}`);
      const report = Bun.inspect(failure);
      for (const marker of markers) expect(report).not.toContain(marker);
      expect(f.restarts()).toBe(0);
    }
    expect(await readFile(f.target)).toEqual(f.oldBinary);
    // Success stays quiet: the update resolves without a summary.
    expect(await reportedUpdate(f)).toBeUndefined();
    expect(await readFile(f.target)).toEqual(f.newBinary);
    await f.preserved();
  } finally { await f.close(); }
}, 30000);

for (const failure of ["restart", "health"] as const) test(`failed new binary ${failure} restores prior binary and checks recovery`, async () => {
  const f = await fixture(failure ? { failure } : {});
  try {
    await expect(f.update()).rejects.toThrow();
    expect(await readFile(f.target)).toEqual(f.oldBinary);
    expect(f.restarts()).toBe(2);
    expect(f.lines.join("\n")).toContain(`connector_update_${failure}_failed`);
    expect(f.lines.join("\n")).toContain("connector_update_rollback_ok");
    expect(f.lines.join("\n")).not.toContain("connector_update_operation_ok");
    await f.preserved();
  } finally { await f.close(); }
}, 30000);

for (const failure of ["hash", "signature", "version", "download"] as const) test(`${failure} failure logs stage and never replaces binary or restarts`, async () => {
  const f = await fixture(failure ? { failure } : {});
  try {
    const before = await lstat(f.target);
    await expect(f.update()).rejects.toHaveProperty("exitCode", failure === "hash" || failure === "signature" ? 11 : failure === "version" ? 12 : 10);
    expect(await readFile(f.target)).toEqual(f.oldBinary);
    expect((await lstat(f.target)).ino).toBe(before.ino);
    expect(f.restarts()).toBe(0);
    expect(f.lines.join("\n")).toContain(`connector_update_${failure === "hash" ? "verify_binary" : failure === "signature" ? "verify_manifest" : failure === "version" ? "prepare" : "download_latest"}_failed`);
    if (failure === "signature") expect(f.requests).not.toContain("/v0.2.20/" + artifact);
    await f.preserved();
  } finally { await f.close(); }
});

test("latest downgrade refused before manifest download; explicit version and allow succeed", async () => {
  const f = await fixture({ version: "0.2.18" });
  try {
    await expect(f.update()).rejects.toThrow("update_downgrade_refused");
    expect(f.requests).toEqual(["/latest.json", "/latest.json.sig"]);
    expect(f.restarts()).toBe(0);
    expect(f.lines.join("\n")).toContain("connector_update_version_failed");
    const floor = await readFile(f.target + ".release-latest.json", "utf8");
    await f.update({ version: "0.2.18", allowDowngrade: true });
    expect(f.restarts()).toBe(1);
    expect(await readFile(f.target + ".release-latest.json", "utf8")).toBe(floor);
  } finally { await f.close(); }
}, 30000);

test("failed rollback reports failure and leaves a recoverable previous binary", async () => {
  const f = await fixture({ failure: "rollback" });
  try {
    await expect(f.update()).rejects.toThrow();
    expect(await readFile(f.target)).toEqual(f.oldBinary);
    expect(f.lines.join("\n")).toContain("connector_update_rollback_failed");
    expect(f.lines.join("\n")).not.toContain("service is healthy");
  } finally { await f.close(); }
}, 30000);

test("an unrelated backup is retained even when an unlocked legacy lock file remains", async () => {
  const f = await fixture();
  try {
    await writeFile(f.target + ".update-previous", "recovery-material");
    await expect(f.update()).rejects.toThrow();
    expect(await readFile(f.target + ".update-previous", "utf8")).toBe("recovery-material");
    await writeFile(f.target + ".update-lock", "other-updater");
    await expect(f.update()).rejects.toThrow();
    expect(await readFile(f.target + ".update-lock", "utf8")).toBe("other-updater");
    expect(f.restarts()).toBe(0);
  } finally { await f.close(); }
}, 30000);

test("binary install on existing hosted unit routes to update, keeps files on preflight failure", async () => {
  const f = await fixture();
  try {
    const dir = join(f.root, ".config/systemd/user"); await mkdir(dir, { recursive: true });
    await writeFile(join(dir, "unbound-connector.service"), "existing-unit");
    const code = await runCli(["install", "--user", "--config", f.config], { home: f.root, stdout: s => f.lines.push(s), stderr: s => f.lines.push(s) });
    expect(code).toBe(1);
    expect(f.lines.join("\n")).toContain("connector_update_preflight_failed");
    expect(f.lines.join("\n")).not.toContain("install_hosted_pair_command_required");
    await f.preserved();
  } finally { await f.close(); }
});

test("installer bootstraps a current updater even for an explicit older target, without premature replacement", async () => {
  const root = await mkdtemp(join(import.meta.dir, ".shell-update-"));
  try {
    const destination = join(root, ".local/bin"), configDir = join(root, ".config/unbound-connector"), unitDir = join(root, ".config/systemd/user");
    for (const dir of [destination, configDir, unitDir, join(root, "v0.2.20")]) await mkdir(dir, { recursive: true });
    const target = join(destination, "unbound-connector");
    await writeFile(target, "old-paired-binary", { mode: 0o755 });
    await writeFile(join(configDir, "config.json"), "private-config-sentinel");
    await writeFile(join(unitDir, "unbound-connector.service"), "private-unit-sentinel");
    // Deliberately refuses preflight: shell must leave the installed inode and
    // pairing files intact and propagate the updater's nonzero exit code.
    const candidate = Buffer.from('#!/bin/sh\n[ "$1" = update ] || exit 99\nprintf "%s\\n" "$@" > "$HOME/update-args"\necho "{\\"code\\":\\"connector_update_preflight_failed\\",\\"errorCode\\":\\"fixture_refusal\\"}"\nexit 7\n');
    const r = release("0.2.20", candidate);
    await writeFile(join(root, "v0.2.20", artifact), candidate);
    await writeFile(join(root, "v0.2.20/manifest.json"), r.bytes);
    await writeFile(join(root, "v0.2.20/manifest.json.sig"), r.signature);
    const source = await readFile(new URL("../../packaging/install.sh", import.meta.url), "utf8");
    const script = join(root, "install.sh"); await writeFile(script, source.replace("version=0.1.0", "version=0.2.20").replace("@CONNECTOR_RELEASE_PUBLIC_KEY@", pem.trim()));
    const before = await lstat(target);
    const child = Bun.spawn(["sh", script, "--user", "--version", "0.2.18", "--allow-downgrade"], { env: { ...process.env, HOME: root, TMPDIR: root, CONNECTOR_RELEASE_BASE_URL: `file://${root}` }, stdout: "pipe", stderr: "pipe" });
    const [stdout, stderr, code] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
    expect(code).toBe(7);
    expect(stdout + stderr).toContain("connector_update_preflight_failed");
    expect(stdout + stderr).not.toContain("private-config-sentinel");
    expect((await lstat(target)).ino).toBe(before.ino);
    expect(await readFile(target, "utf8")).toBe("old-paired-binary");
    expect(await readFile(join(configDir, "config.json"), "utf8")).toBe("private-config-sentinel");
    expect(await readFile(join(unitDir, "unbound-connector.service"), "utf8")).toBe("private-unit-sentinel");
    const args = await readFile(join(root, "update-args"), "utf8");
    expect(args).toContain("update\n--user\n--config\n");
    expect(args).toContain("--version\n0.2.18");
    expect(args).toContain("--allow-downgrade");
    expect(args).not.toContain("--code");
    expect(await readFile(target + ".release-public.pem", "utf8")).toBe(pem);
  } finally { await rm(root, { recursive: true, force: true }); }
});

test("install preflight refuses a fresh pairing code against committed pairing without publishing", async () => {
  const f = await fixture();
  try {
    const before = await lstat(f.target);
    const code = await runCli(["install", "--check", "--code", "private-code-sentinel", "--config", f.config], { home: f.root, stdout: s => f.lines.push(s), stderr: s => f.lines.push(s), request: async () => { throw Error("must_not_redeem"); } });
    expect(code).toBe(1);
    expect(f.lines.join("\n")).toContain("pair_used");
    expect(f.lines.join("\n")).not.toContain("private-code-sentinel");
    expect((await lstat(f.target)).ino).toBe(before.ino);
    await f.preserved();
  } finally { await f.close(); }
});

test.skipIf(process.getuid?.() === 0)("system updates refuse a non-root operator before network or restart", async () => {
  const f = await fixture();
  try {
    await expect(f.update({ system: true })).rejects.toThrow("update_service_owner_required");
    expect(f.requests).toEqual([]);
    expect(f.calls).toEqual([]);
    expect(f.lines.join("\n")).toContain("connector_update_preflight_failed");
  } finally { await f.close(); }
});

test("doctor MCP probe reads existing auth without migrations or token creation", async () => {
  const { Database } = await import("bun:sqlite");
  const { openControl } = await import("../../src/cli/control");
  const { doctor } = await import("../../src/cli/doctor");
  const f = await fixture();
  const dbPath = join(f.configData.dataDir, "delivery.sqlite");
  let close: (() => Promise<void>) | undefined;
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch(request) {
    expect(request.headers.get("authorization")).toBe("Bearer private-mcp-fixture");
    return Response.json({ jsonrpc: "2.0", id: 1, result: {} });
  } });
  try {
    await f.stop();
    const db = new Database(dbPath);
    db.query("UPDATE phone_mcp_config SET token=? WHERE binding_id=?").run("private-mcp-fixture", f.configData.e2e!.hosted!.binding); db.close();
    const before = await readFile(dbPath);
    close = await openControl(f.configData.dataDir, () => ({ version: "0.2.19", uptimeMs: 100, listenUrl: "http://127.0.0.1:8787", storage: { path: dbPath, bytes: 1 }, bindings: [{ id: f.configData.e2e!.hosted!.binding, kind: "openclaw", profile: "openclaw", hermesConnected: false, lastSeenAt: null, queuedToApp: 0, queuedToHermes: 0, conversations: 0, mcpUrl: `http://127.0.0.1:${server.port}/mcp/phone` }] }));
    await doctor({ dataDir: f.configData.dataDir, listen: f.configData.listen, devPlaintext: true }, s => f.lines.push(s), () => null, async () => ({ code: 0, stdout: "yes" }), f.config, f.root);
    expect(f.lines.join("\n")).toContain("OK mcp-1:");
    expect(f.lines.join("\n")).not.toContain("private-mcp-fixture");
    expect(await readFile(dbPath)).toEqual(before);
  } finally { await close?.(); server.stop(true); await f.close(); }
});

test("bootstrap publishes only at the service boundary and restores old code on setup failure", async () => {
  const { install, installPublication } = await import("../../src/cli/install");
  const f = await fixture();
  try {
    const candidate = join(f.root, "candidate"); await writeFile(candidate, f.newBinary, { mode: 0o755 });
    const publication = await installPublication(candidate, f.target, line => f.lines.push(line));
    const home = join(f.root, "home");
    const config = { dataDir: join(home, "data"), listen: { host: "127.0.0.1", port: 8787 }, e2e: { port: 8788, tlsKey: "/key", tlsCert: "/cert" } };
    const args = parseArgs(["install", "--user"]);
    const run: Execute = async argv => {
      if (argv.includes("enable")) {
        expect(await readFile(f.target)).toEqual(f.newBinary);
        return { code: 1, stdout: "" };
      }
      expect(await readFile(f.target)).toEqual(f.oldBinary);
      return { code: 0, stdout: "Linger=yes" };
    };
    try {
      await expect(install(args, config, join(home, "config.json"), line => f.lines.push(line), home, f.target, run, undefined, config, publication.publish)).rejects.toThrow();
    } finally { await publication.finish(false); }
    expect(await readFile(f.target)).toEqual(f.oldBinary);
    expect(f.lines.join("\n")).toContain("connector_install_rollback_ok");
  } finally { await f.close(); }
});

for (const failure of ["restart_timeout", "health_timeout"] as const) test(`${failure} logs unknown outcome and checks rollback instead of claiming success`, async () => {
  const f = await fixture(failure ? { failure } : {});
  try {
    await expect(f.update()).rejects.toHaveProperty("exitCode", failure === "restart_timeout" ? 13 : 14);
    expect(f.lines.join("\n")).toContain("connector_update_operation_timed_out");
    expect(f.lines.join("\n")).not.toContain("connector_update_operation_failed");
    const stageCode = failure === "restart_timeout" ? "connector_update_restart_timed_out" : "connector_update_health_timed_out";
    expect(f.lines.join("\n")).toContain(stageCode);
    const stage = f.lines.map(line => line.startsWith("{") ? JSON.parse(line) : null).find(line => line?.code === stageCode);
    expect(stage).toMatchObject({ errorKind: "timeout", errno: "other" });
    expect(f.lines.join("\n")).toContain("connector_update_rollback_ok");
    expect(f.lines.join("\n")).not.toContain("connector_update_operation_ok");
    expect(await readFile(f.target)).toEqual(f.oldBinary);
  } finally { await f.close(); }
}, 30000);

for (const problem of ["unsafe-pin", "unit-mismatch", "missing-pin"] as const) test(`${problem} preflight logs refusal before download or replacement`, async () => {
  const f = await fixture();
  try {
    if (problem === "unsafe-pin") await chmod(f.target + ".release-public.pem", 0o666);
    if (problem === "unit-mismatch") await writeFile(f.unit, "ExecStart=/another-service\n");
    if (problem === "missing-pin") await rm(f.target + ".release-public.pem");
    await expect(f.update()).rejects.toHaveProperty("exitCode", 1);
    expect(f.lines.join("\n")).toContain("connector_update_preflight_failed");
    expect(f.requests).toEqual([]);
    expect(f.restarts()).toBe(0);
    expect(await readFile(f.target)).toEqual(f.oldBinary);
    await f.preserved();
  } finally { await f.close(); }
});

for (const failure of ["doctor", "candidate_doctor"] as const) test(`${failure} reports the sanitized failed check and preserves the old binary`, async () => {
  const f = await fixture(failure ? { failure } : {});
  try {
    await expect(f.update()).rejects.toHaveProperty("exitCode", failure === "doctor" ? 1 : 12);
    expect(f.lines.join("\n")).toContain("update_doctor_mcp");
    expect(f.lines.join("\n")).not.toContain("private-doctor-sentinel");
    expect(f.restarts()).toBe(0);
    expect(await readFile(f.target)).toEqual(f.oldBinary);
  } finally { await f.close(); }
});


test("a newer installed executable with an older running daemon cannot bypass downgrade refusal", async () => {
  const f = await fixture({ failure: "installed_version" });
  try {
    await expect(f.update()).rejects.toHaveProperty("errorCode", "update_service_version_mismatch");
    expect(f.lines.join("\n")).toContain("connector_update_health_before_failed");
    expect(f.requests).toEqual([]);
    expect(f.restarts()).toBe(0);
    expect(await readFile(f.target)).toEqual(f.oldBinary);
  } finally { await f.close(); }
});


test("update accepts the installer's literal $vault paths", async () => {
  const f = await fixture({ dollarPath: true });
  try { await f.update(); expect(f.lines.join()).toContain("connector_update_operation_ok"); }
  finally { await f.close(); }
}, 30000);


for (const failure of [undefined, "version"] as const) test(`cleanup failure keeps one terminal outcome and the original result (${failure ?? "healthy"})`, async () => {
  const f = await fixture(failure ? { failure } : {});
  try {
    let staged: string | undefined;
    const action = f.update({ out: (line: string) => {
      f.lines.push(line);
      if (/"connector_update_prepare_(ok|failed)"/.test(line)) staged = readdirSync(f.root).find(name => name.startsWith(".unbound-update-"));
      if (line.includes('"connector_update_cleanup_started"') && staged) {
        const path = join(f.root, staged);
        if (existsSync(path)) unlinkSync(path);
        mkdirSync(path);
      }
    } });
    if (failure) await expect(action).rejects.toHaveProperty("exitCode", 12);
    else await action;
    const events = f.lines.filter(line => line.startsWith("{")).map(line => JSON.parse(line));
    const terminal = events.filter(e => /^connector_update_operation_(ok|failed|timed_out)$/.test(e.code));
    expect(terminal).toHaveLength(1);
    expect(terminal[0].code).toBe(failure ? "connector_update_operation_failed" : "connector_update_operation_ok");
    expect(events.some(e => e.code === "connector_update_cleanup_failed")).toBe(true);
    if (!failure) { expect(terminal[0].cleanupWarning).toBe(true); expect(f.lines.join()).toContain("cleanup warning"); }
    // A cleanup error must still close the kernel lock, including in callers
    // that keep running rather than exiting the CLI process immediately.
    if (failure) await expect(f.update()).rejects.toHaveProperty("errorCode", "update_binary_version_mismatch");
    else await f.update();
  } finally { await f.close(); }
}, 30000);


for (const pointer of ["unsigned", "invalid", "old"] as const) test(`latest refuses ${pointer} pointer before manifest download`, async () => {
  const f = await fixture({ pointer });
  try {
    await expect(f.update()).rejects.toThrow();
    expect(f.requests).not.toContain("/v0.2.20/manifest.json");
    expect(f.restarts()).toBe(0);
    expect(f.lines.join()).toContain("connector_update_operation_failed");
    expect(f.lines.join()).not.toContain("connector_update_operation_ok");
  } finally { await f.close(); }
});
test("same version reports already current and advances the protected freshness floor", async () => {
  const f = await fixture({ pointer: "same" });
  try {
    await f.update();
    expect(f.restarts()).toBe(0);
    expect(f.lines.join()).toContain("already at 0.2.19 (pointer issued 2026-10-29T00:00:00.000Z)");
    expect(f.lines.join()).toContain("connector_update_operation_already_current");
    expect(f.lines.join()).not.toContain("connector_update_operation_ok");
    expect(JSON.parse(await readFile(f.target + ".release-latest.json", "utf8")).issuedAt).toBe("2026-10-29T00:00:00.000Z");
    expect(f.requests).toEqual(["/latest.json", "/latest.json.sig"]);
  } finally { await f.close(); }
});

for (const stopped of [false, true]) test(`update rewrites a stale user unit before health checks (${stopped ? "failed daemon" : "same version"})`, async () => {
  const f = await fixture({ pointer: "same" });
  try {
    const original = await readFile(f.unit, "utf8");
    const stale = original.replace("NoNewPrivileges=true\n", "NoNewPrivileges=true\nPrivateDevices=true\nProtectKernelModules=true\nProtectKernelTunables=true\nProtectControlGroups=true\nPrivateTmp=true\nProtectSystem=strict\nProtectHome=read-only\nReadWritePaths=\"/data\"\n");
    await writeFile(f.unit, stale);
    if (stopped) await f.stop();
    await f.update();
    const repaired = await readFile(f.unit, "utf8");
    for (const option of ["PrivateDevices", "ProtectKernelModules"]) expect(repaired).not.toContain(`${option}=`);
    for (const option of ["ProtectKernelTunables=true", "ProtectControlGroups=true", "PrivateTmp=true", "ProtectSystem=strict", "ProtectHome=read-only", 'ReadWritePaths="/data"']) expect(repaired).toContain(option);
    expect(repaired.match(/^ExecStart=.*$/m)?.[0]).toBe(original.match(/^ExecStart=.*$/m)?.[0]);
    const reload = f.calls.findIndex(argv => argv.includes("daemon-reload"));
    const restart = f.calls.findIndex(argv => argv.includes("restart"));
    const status = f.calls.findIndex(argv => argv.includes("status"));
    expect(reload).toBeGreaterThanOrEqual(0);
    expect(restart).toBeGreaterThan(reload);
    expect(status).toBeGreaterThan(restart);
    expect(f.lines.join()).toContain("connector_update_unit_ok");
    expect(f.restarts()).toBe(1);
    await f.preserved();
    await f.update();
    expect(f.restarts()).toBe(1);
  } finally { await f.close(); }
}, 30000);

async function updateWithBlockedFloor(f: Awaited<ReturnType<typeof fixture>>) {
  const floorPath = f.target + ".release-latest.json", saved = floorPath + ".test-saved";
  let blockerInstalled = false, setupError: unknown;
  await f.update({ out: (line: string) => {
    f.lines.push(line);
    if (blockerInstalled || setupError !== undefined || !line.startsWith("{") ||
      JSON.parse(line).code !== "connector_update_commit_started") return;
    try {
      renameSync(floorPath, saved);
      try {
        mkdirSync(floorPath);
        blockerInstalled = true;
      } catch (error) {
        setupError = error;
        renameSync(saved, floorPath);
        throw error;
      }
    } catch (error) {
      setupError ??= error;
      throw error;
    }
  } });
  // Finalization can catch an error thrown from the out callback.
  if (setupError !== undefined) throw setupError;
  expect(blockerInstalled).toBe(true);
  rmdirSync(floorPath);
  renameSync(saved, floorPath);
}

test("pointer commit failure fixture preserves the candidate doctor error before commit", async () => {
  const f = await fixture({ failure: "candidate_doctor" });
  try {
    const floorPath = f.target + ".release-latest.json";
    const floor = await readFile(floorPath);
    await expect(updateWithBlockedFloor(f)).rejects.toMatchObject({ exitCode: 12, errorCode: "update_doctor_failed" });
    expect(f.lines.some(line => line.startsWith("{") && JSON.parse(line).code === "connector_update_commit_started")).toBe(false);
    expect(await readFile(floorPath)).toEqual(floor);
  } finally { await f.close(); }
});

for (const retry of ["same", "newer", "explicit"] as const) test(`pointer commit failure resumes before ${retry} retry and does not block the next release`, async () => {
  const f = await fixture();
  try {
    const floorPath = f.target + ".release-latest.json";
    await updateWithBlockedFloor(f);
    const outcomes: string[] = [];
    expect(await readFile(f.target)).toEqual(f.newBinary);
    expect(await readFile(f.target + ".update-previous")).toEqual(f.oldBinary);
    const firstEvents = f.lines.filter(line => line.startsWith("{")).map(line => JSON.parse(line));
    if (retry !== "same") await f.publish("0.2.21");
    const retryStart = f.lines.length;
    let finalizedBeforeDownload = false;
    await f.update({ ...(retry === "explicit" ? { version: "0.2.21" } : {}), out: (line: string) => {
      f.lines.push(line);
      if (line.includes('"connector_update_download_latest_started"')) {
        finalizedBeforeDownload = !existsSync(f.target + ".update-previous") && !existsSync(f.target + ".update-pending.json") &&
          JSON.parse(readFileSync(floorPath, "utf8")).version === "0.2.20";
      }
    } }).then(() => outcomes.push("ok"), e => outcomes.push(`exit ${e.exitCode}`));
    const retryEvents = f.lines.slice(retryStart);
    const leftovers = await readdir(f.root);
    await f.publish(retry === "same" ? "0.2.21" : "0.2.22");
    await f.update().then(() => outcomes.push("ok"), e => outcomes.push(`exit ${e.exitCode}`));
    expect(outcomes).toEqual(["ok", "ok"]);
    expect(finalizedBeforeDownload).toBe(true);
    expect(firstEvents.some(e => e.code === "connector_update_finalization_degraded" && e.errorCode === "update_finalization_pending")).toBe(true);
    expect(firstEvents.filter(e => e.code === "connector_update_operation_ok")).toHaveLength(1);
    expect(firstEvents.find(e => e.code === "connector_update_operation_ok").finalizationWarning).toBe(true);
    expect(firstEvents.some(e => e.code === "connector_update_operation_failed")).toBe(false);
    expect(retryEvents.join()).toContain("connector_update_finalization_ok");
    expect(retryEvents.findIndex(line => line.includes('"connector_update_resume_ok"'))).toBeLessThan(retryEvents.findIndex(line => line.includes('"connector_update_download_latest_started"')));
    expect(leftovers).not.toContain("unbound-connector.update-previous");
    expect(await readFile(f.target)).toEqual(f.newBinary);
    await f.preserved();
  } finally { await f.close(); }
}, 30000);

test("resume callback reports the closed filesystem diagnostic", async () => {
  const f = await fixture();
  const failure = Object.assign(new Error("resume diagnostic fixture"), { code: "ENOENT", syscall: "open" });
  let injected = false;
  try {
    const error = await f.update({ out: (line: string) => {
      f.lines.push(line);
      if (!injected && JSON.parse(line).code === "connector_update_resume_ok") {
        injected = true;
        throw failure;
      }
    } }).catch((error: unknown) => error);
    expect(error).toBeInstanceOf(CliError);
    expect(error).toMatchObject({ errorCode: "update_resume_failed", exitCode: 12 });
    expect((error as CliError).diagnostic).toEqual({ errorKind: "fs", errno: "ENOENT" });
    const failed = f.lines.map(line => JSON.parse(line)).find(line => line.code === "connector_update_resume_failed");
    expect(failed).toMatchObject({ errorCode: "update_resume_failed", errorKind: "fs", errno: "ENOENT" });
  } finally { await f.close(); }
});

test("failure kinds distinguish syscall metadata, parsing and stage timeouts", () => {
  const cases: readonly {
    error: unknown;
    timedOut?: boolean;
    lock?: boolean;
    kind: UpdateFailureDiagnostic["errorKind"];
    errno: UpdateFailureDiagnostic["errno"];
  }[] = [
    { error: { syscall: "open", code: "ENOENT" }, kind: "fs", errno: "ENOENT" },
    { error: { syscall: "spawn /fixture/bin", code: "ENOENT" }, kind: "spawn", errno: "ENOENT" },
    { error: { syscall: "connect", code: "ETIMEDOUT" }, kind: "socket", errno: "ETIMEDOUT" },
    { error: new SyntaxError(), kind: "parse", errno: "other" },
    { error: { syscall: "connect", code: "ETIMEDOUT" }, timedOut: true, kind: "timeout", errno: "ETIMEDOUT" },
    { error: { code: "EWOULDBLOCK" }, lock: true, kind: "fs", errno: "EWOULDBLOCK" },
    { error: { code: "EWOULDBLOCK" }, kind: "other", errno: "EWOULDBLOCK" },
    { error: { code: "ENOENT" }, kind: "other", errno: "ENOENT" },
    { error: "ENOENT", kind: "other", errno: "other" },
    { error: null, kind: "other", errno: "other" },
  ];
  for (const { error, timedOut = false, lock = false, kind, errno } of cases) {
    expect(classifyUpdateFailure(error, timedOut, lock)).toEqual({ errorKind: kind, errno });
  }
});

test("failure errno accepts only the closed vocabulary", () => {
  const acceptedErrnos = [
    "ENOENT", "EACCES", "EPERM", "EEXIST", "ENOTDIR", "EISDIR", "ENOSPC",
    "EIO", "EROFS", "ELOOP", "EWOULDBLOCK", "EAGAIN", "ECONNREFUSED", "EPIPE", "ETIMEDOUT",
  ] as const;
  for (const code of acceptedErrnos) {
    expect(classifyUpdateFailure({ code }, false, false).errno).toBe(code);
  }
  for (const code of ["EADDRINUSE", "enoent", "ENOENT ", 2, null, undefined]) {
    expect(classifyUpdateFailure({ code }, false, false).errno).toBe("other");
  }
});

test("a stage handles throwing error metadata getters", async () => {
  const f = await fixture();
  const failure = new Error();
  const unreadable = () => { throw new Error("unreadable metadata"); };
  for (const field of ["name", "code", "syscall"]) Object.defineProperty(failure, field, { get: unreadable });
  try {
    await expect(f.update({ out: (line: string) => {
      if (line.includes('"connector_update_resume_ok"')) throw failure;
    } })).rejects.toMatchObject({
      errorCode: "update_resume_failed", exitCode: 12, diagnostic: { errorKind: "other", errno: "other" },
    });
  } finally { await f.close(); }
});

test("a stage preserves a coded refusal and its vetted diagnostic", async () => {
  const f = await fixture();
  const diagnostic = { errorKind: "spawn", errno: "EAGAIN" } as const;
  const failure = new CliError("Fixture service refusal.", 2, "update_service_action_failed", diagnostic);
  try {
    await expect(f.update({ out: (line: string) => {
      f.lines.push(line);
      if (line.includes('"connector_update_resume_ok"')) throw failure;
    } })).rejects.toMatchObject({ errorCode: "update_service_action_failed", exitCode: 12, diagnostic });
    const failed = f.lines.map(line => JSON.parse(line)).find(line => line.code === "connector_update_resume_failed");
    expect(failed).toMatchObject({ errorCode: "update_service_action_failed", ...diagnostic });
  } finally { await f.close(); }
});

test("resume carries the rollback failure diagnostic through its enclosing stage", async () => {
  const f = await fixture();
  const interrupted = new Error("interrupted before rollback");
  try {
    await expect(f.update({ out: (line: string) => {
      if (line.includes('"connector_update_replace_ok"')) throw new Error("interrupted after replace");
      if (line.includes('"connector_update_rollback_started"')) throw interrupted;
    } })).rejects.toBe(interrupted);
    expect(await readFile(f.target)).toEqual(f.newBinary);

    let rollingBack = false;
    const failure = Object.assign(new Error(), { syscall: "spawn", code: "EACCES" });
    const run: Execute = async argv => {
      if (argv[0] === "systemctl" && argv.includes("restart") && !rollingBack) return { code: 1, stdout: "" };
      if (argv[0] === "systemctl" && argv.includes("reset-failed") && rollingBack) throw failure;
      return f.run(argv);
    };
    const diagnostic = { errorKind: "spawn", errno: "EACCES" };
    await expect(f.update({ run, out: (line: string) => {
      f.lines.push(line);
      if (line.includes('"connector_update_rollback_started"')) rollingBack = true;
    } })).rejects.toMatchObject({ errorCode: "update_rollback_failed", exitCode: 12, diagnostic });
    const failedStages = f.lines.map(line => JSON.parse(line)).filter(line =>
      line.code === "connector_update_rollback_failed" || line.code === "connector_update_resume_failed");
    expect(failedStages.map(({ code, errorCode, errorKind, errno }) => ({ code, errorCode, errorKind, errno }))).toEqual([
      { code: "connector_update_rollback_failed", errorCode: "update_rollback_failed", ...diagnostic },
      { code: "connector_update_resume_failed", errorCode: "update_rollback_failed", ...diagnostic },
    ]);
    expect(await readFile(f.target)).toEqual(f.oldBinary);
  } finally { await f.close(); }
});

test("update CLI emits closed diagnostics without exposing raw failure data in either stream or the result", async () => {
  const f = await fixture();
  const target = join(f.root, ".local/bin/unbound-connector");
  const { unit } = defaultPaths(false, f.root);
  const stdout: string[] = [], stderr: string[] = [];
  const canaries = {
    message: "private-update-message-canary",
    path: "/private-update-path-canary",
    stack: "private-update-stack-canary",
    stderr: "private-update-child-stderr-canary",
  };
  const failure = Object.assign(new Error(canaries.message), canaries, { syscall: "open", code: "ENOENT" });
  try {
    await mkdir(join(f.root, ".local/bin"), { recursive: true });
    await copyFile(f.target, target);
    await copyFile(f.target + ".release-public.pem", target + ".release-public.pem");
    await mkdir(join(f.root, ".config/systemd/user"), { recursive: true });
    await writeFile(unit, renderUnit(f.configData, f.config, target, false, false), { mode: 0o644 });
    const execute: Execute = argv => argv.includes("--property=FragmentPath")
      ? Promise.resolve({ code: 0, stdout: unit }) : f.run(argv);
    const exit = await runCli(["update", "--user", "--config", f.config], {
      home: f.root, execute,
      stdout: line => {
        stdout.push(line);
        if (line.includes('"connector_update_resume_ok"')) throw failure;
      },
      stderr: line => stderr.push(line),
    });
    expect(exit).toBe(12);
    const diagnostic = { errorCode: "update_resume_failed", errorKind: "fs", errno: "ENOENT" };
    const events = stdout.filter(line => line.startsWith("{")).map(line => JSON.parse(line));
    expect(events.find(event => event.code === "connector_update_resume_failed")).toMatchObject(diagnostic);
    expect(events.filter(event => "errorKind" in event || "errno" in event).map(event => event.code))
      .toEqual(["connector_update_resume_failed"]);
    expect(JSON.parse(stderr[0]!)).toMatchObject({ code: "cli_operation_failed", ...diagnostic });

    const resultBytes = await readFile(target + ".update-result.json");
    for (const output of [stdout.join("\n"), stderr.join("\n"), resultBytes]) {
      for (const canary of Object.values(canaries)) expect(output.includes(canary)).toBe(false);
    }
    const result = JSON.parse(resultBytes.toString("utf8"));
    expect(Object.keys(result).sort()).toEqual(["at", "elapsedMs", "errorCode", "outcome"]);
    expect(result).toMatchObject({ outcome: "failed", errorCode: "update_resume_failed" });
    const status: string[] = [];
    expect(await runCli(["status", "--json", "--config", f.config], {
      home: f.root, execute, stdout: line => status.push(line), stderr: line => stderr.push(line),
    })).toBe(0);
    expect(JSON.parse(status[0]!).autoUpdate.lastResult).toEqual(result);
  } finally { await f.close(); }
});

test("unsafe leftover pointer preparation is refused before binary replacement", async () => {
  const f = await fixture();
  try {
    await mkdir(f.target + ".release-latest.pending");
    await expect(f.update()).rejects.toHaveProperty("exitCode", 12);
    expect(await readFile(f.target)).toEqual(f.oldBinary);
    expect(f.restarts()).toBe(0);
    expect(f.lines.join()).toContain("connector_update_resume_failed");
    expect(f.lines.join()).not.toContain("connector_update_replace_started");
  } finally { await f.close(); }
});

for (const explicit of [false, true]) test(`committed floor with failed backup removal resumes idempotently (explicit=${explicit})`, async () => {
  const f = await fixture();
  try {
    const backup = f.target + ".update-previous", saved = backup + ".test-saved";
    await f.update({ ...(explicit ? { version: "0.2.20" } : {}), out: (line: string) => {
      f.lines.push(line);
      if (line.includes('"connector_update_commit_started"')) { renameSync(backup, saved); mkdirSync(backup); }
    } });
    expect(f.lines.join()).toContain("update_finalization_pending");
    expect(JSON.parse(await readFile(f.target + ".release-latest.json", "utf8")).version).toBe(explicit ? "0.2.19" : "0.2.20");
    rmdirSync(backup); renameSync(saved, backup);
    await f.update();
    expect(f.lines.join()).toContain("connector_update_resume_ok");
    expect(await readdir(f.root)).not.toContain("unbound-connector.update-previous");
    expect(f.restarts()).toBe(1);
  } finally { await f.close(); }
}, 30000);

test("repeated finalization failure stays successful and resumes after backup removal", async () => {
  const f = await fixture();
  try {
    const pending = f.target + ".update-pending.json", saved = pending + ".test-saved";
    await f.update({ out: (line: string) => {
      f.lines.push(line);
      if (line.includes('"connector_update_commit_started"')) { renameSync(pending, saved); mkdirSync(pending); }
    } });
    expect(await readdir(f.root)).not.toContain("unbound-connector.update-previous");
    rmdirSync(pending); renameSync(saved, pending);
    f.lines.length = 0; f.requests.length = 0;
    await f.update({ out: (line: string) => {
      f.lines.push(line);
      if (line.includes('"connector_update_commit_started"')) { renameSync(pending, saved); mkdirSync(pending); }
    } });
    expect(f.requests).toEqual([]);
    expect(f.lines.join()).toContain("update_finalization_pending");
    expect(f.lines.join()).toContain("connector_update_operation_ok");
    expect(f.lines.join()).not.toContain("connector_update_operation_failed");
    rmdirSync(pending); renameSync(saved, pending);
    await f.update();
    expect(f.lines.join()).toContain("connector_update_finalization_ok");
    expect(await readdir(f.root)).not.toContain("unbound-connector.update-pending.json");
    expect(f.restarts()).toBe(1);
  } finally { await f.close(); }
}, 30000);

// First update of the recovery cases: it succeeds, but the freshness floor is
// a directory at commit time, so finalization stays pending. A failure here is
// reported through the updater's finite summary, not the bare error code.
async function pendingFinalization(f: Awaited<ReturnType<typeof fixture>>, extra: { run?: Execute } = {}) {
  const floorPath = f.target + ".release-latest.json", floor = await readFile(floorPath);
  let commits = 0;
  await reportedUpdate(f, { ...extra, out: (line: string) => {
    f.lines.push(line);
    if (line.includes('"connector_update_commit_started"')) { commits++; unlinkSync(floorPath); mkdirSync(floorPath); }
  } });
  rmdirSync(floorPath); await writeFile(floorPath, floor, { mode: 0o644 });
  return commits;
}

test("recovery setup failure reports only its stage and doctor check", async () => {
  const markers = ["/sentinel-private/path", "https://sentinel.invalid/x?token=1", "sk-sentinel-0123456789", "gw-byoc-sentinel"];
  const noise = markers.join(" ");
  for (const [stdout, check] of [
    [`OK config: ${noise}\nFAIL mcp-1: ${noise}\n`, "update_doctor_mcp"],
    [`FAIL config: ${noise}\nFAIL mcp-1: ${noise}\nFAIL mcp-2: ${noise}\n`, "update_doctor_config,update_doctor_mcp"],
    [`FAIL unknown-check: ${noise}\n`, "unclassified"],
  ] as const) {
    const f = await fixture();
    try {
      const run: Execute = async argv => argv[1] === "doctor" ? { code: 1, stdout } : f.run(argv);
      const failure = await pendingFinalization(f, { run }).then(() => undefined, (error: unknown) => error);
      expect(failure).toBeInstanceOf(Error);
      expect((failure as Error).message).toBe(`real runtime update failed: stage=health_before error=update_doctor_failed doctor_check=${check}`);
      expect((failure as Error).cause).toHaveProperty("errorCode", "update_doctor_failed");
      const report = Bun.inspect(failure);
      for (const marker of markers) expect(report).not.toContain(marker);
      expect(f.requests).toEqual([]);
      expect(f.restarts()).toBe(0);
      expect(await readFile(f.target)).toEqual(f.oldBinary);
    } finally { await f.close(); }
  }
}, 30000);

for (const mismatch of ["current", "backup", "unrecorded"] as const) test(`unmatched ${mismatch} recovery material is refused and retained`, async () => {
  const f = await fixture();
  try {
    expect(await pendingFinalization(f)).toBe(1);
    if (mismatch === "current") await writeFile(f.target, Buffer.concat([f.newBinary, Buffer.from("\n")]));
    if (mismatch === "backup") await writeFile(f.target + ".update-previous", "unrelated-recovery-material");
    if (mismatch === "unrecorded") await rm(f.target + ".update-pending.json", { force: true });
    const backup = await readFile(f.target + ".update-previous");
    f.lines.length = 0; f.requests.length = 0;
    await expect(f.update()).rejects.toHaveProperty("errorCode", "update_backup_conflict");
    expect(await readFile(f.target + ".update-previous")).toEqual(backup);
    expect(f.requests).toEqual([]);
    expect(f.lines.join()).toContain("connector_update_resume_failed");
    expect(f.lines.join()).toContain("connector_update_operation_failed");
  } finally { await f.close(); }
}, 30000);

test("runtime health rejects a pairing store that cannot be reopened after restart", async () => {
  const f = await runtimeFixture({ hosted: true });
  try {
    await writeFile(join(f.configData.dataDir, "e2e-wrapping.key"), Buffer.alloc(32), { mode: 0o600 });
    await expect(f.update()).rejects.toThrow();
    expect(f.lines.join()).not.toContain("connector_update_operation_ok");
    expect(f.lines.join()).toContain("connector_update_operation_failed");
    expect(f.lines.join()).toContain("connector_update_rollback_failed");
  } finally { await f.close(); }
}, 30000);


test("freshness floor preserves signed microseconds", async () => {
  const f = await fixture({ issuedAt: "2026-10-29T00:00:00.123455Z", floorIssuedAt: "2026-10-29T00:00:00.123456Z" });
  try {
    await expect(f.update()).rejects.toHaveProperty("errorCode", "update_pointer_stale");
    expect(f.restarts()).toBe(0);
    expect(f.lines.join()).toContain("connector_update_operation_failed");
  } finally { await f.close(); }
});


test("latest reads the freshness floor after acquiring the update lock", async () => {
  const f = await fixture();
  try {
    await expect(f.update({ out: (line: string) => {
      f.lines.push(line);
      if (line.includes('"connector_update_lock_started"')) {
        // Another same-version check completed between preflight and lock.
        writeFileSync(f.target + ".release-latest.json", JSON.stringify({ version: "0.2.19", issuedAt: "2026-10-30T00:00:00.000Z" }));
      }
    } })).rejects.toHaveProperty("errorCode", "update_pointer_stale");
    expect(f.restarts()).toBe(0);
    expect(f.lines.join()).toContain("connector_update_operation_failed");
  } finally { await f.close(); }
});

for (const automatic of [false, true]) test(`update installs a missing timer, including an already-current release (automatic=${automatic})`, async () => {
  const f = await fixture({ pointer: "same" });
  try {
    await f.update({ automatic });
    expect(await readFile(join(f.root, "unbound-connector-update.timer"), "utf8")).toContain("Persistent=true");
    expect(await readFile(join(f.root, "unbound-connector-update.service"), "utf8")).toContain("update --automatic");
    expect(f.calls).toContainEqual(["systemctl", "--user", "enable", "--now", "unbound-connector-update.timer"]);
    expect(f.restarts()).toBe(0);
    expect(JSON.parse(await readFile(f.target + ".update-result.json", "utf8")).outcome).toBe("already_current");
    await f.preserved();
  } finally { await f.close(); }
});

for (const automatic of [false, true]) test(`update respects persisted opt-out (automatic=${automatic})`, async () => {
  const f = await fixture();
  try {
    await writeFile(f.config, JSON.stringify({ ...f.configData, autoUpdate: false }));
    await f.update({ automatic });
    expect(existsSync(join(f.root, "unbound-connector-update.timer"))).toBe(false);
    expect(f.calls.some(argv => argv.includes("enable"))).toBe(false);
    expect(f.requests.length === 0).toBe(automatic);
    expect(f.restarts()).toBe(automatic ? 0 : 1);
    expect(f.lines.join()).toContain('"enabled":false');
    if (automatic) expect(f.lines.join()).toContain("connector_update_operation_disabled");
  } finally { await f.close(); }
}, 30000);

for (const signal of ["turn", "pair", "openclaw", "queue"] as const) test(`activity beginning during download defers update (${signal})`, async () => {
  const f = await fixture();
  try {
    let statusCalls = 0;
    const run: Execute = async argv => {
      const result = await f.run(argv);
      if (!argv.includes("status") || result.code !== 0 || ++statusCalls < 2) return result;
      const state = JSON.parse(result.stdout);
      if (signal === "turn") state.updateBusy = true;
      if (signal === "pair") state.bindings[0].pairing.active = true;
      if (signal === "openclaw") state.bindings[0].openclawState = "pairing_pending";
      if (signal === "queue") state.bindings[0].queuedToHermes = 1;
      return { ...result, stdout: JSON.stringify(state) };
    };
    await f.update({ automatic: true, run });
    expect(f.restarts()).toBe(0);
    expect(await readFile(f.target)).toEqual(f.oldBinary);
    expect(f.lines.join()).toContain("connector_update_operation_deferred");
    expect(f.lines.join()).toContain("update_activity_busy");
    expect(f.lines.join()).not.toContain("connector_update_replace_started");
    expect(existsSync(f.target + ".update-pending.json")).toBe(false);
    expect(JSON.parse(await readFile(f.target + ".update-result.json", "utf8")).outcome).toBe("deferred");
    await f.preserved();
  } finally { await f.close(); }
});

test("failed health and confirmed rollback remain available to status", async () => {
  const f = await fixture({ failure: "health" });
  try {
    await expect(f.update({ automatic: true })).rejects.toHaveProperty("exitCode", 14);
    const result = JSON.parse(await readFile(f.target + ".update-result.json", "utf8"));
    expect(result.outcome).toBe("failed");
    expect(result.errorCode).toBe("update_health_unavailable");
    expect(result.rollback).toBe("ok");
    expect(f.lines.join()).toContain("connector_update_health_failed");
    expect(f.lines.join()).toContain("connector_update_rollback_ok");
  } finally { await f.close(); }
}, 30000);

test("invalid release channel and automatic release overrides fail before scheduler or network actions", async () => {
  const f = await fixture();
  try {
    await expect(f.update({ base: "https://private-channel-canary.invalid/?secret=private-canary" })).rejects.toHaveProperty("errorCode", "update_release_url_invalid");
    await expect(f.update({ automatic: true, version: "0.2.18", allowDowngrade: true })).rejects.toHaveProperty("errorCode", "update_automatic_release_override_refused");
    expect(f.requests).toEqual([]);
    expect(f.restarts()).toBe(0);
    expect(f.lines.join()).toContain("connector_update_preflight_failed");
    expect(f.lines.join()).not.toContain("private-canary");
    expect(existsSync(join(f.root, "unbound-connector-update.timer"))).toBe(false);
  } finally { await f.close(); }
}, 30000);

test("active code-pair offer defers automatic restart; ending it allows update", async () => {
  const f = await runtimeFixture({ hosted: true });
  try {
    const offer = await f.codeOffer();
    await f.update({ automatic: true });
    expect(f.lines.join()).toContain("update_activity_busy");
    expect(f.lines.join()).toContain("connector_update_operation_deferred");
    expect(f.restarts()).toBe(0);
    expect((await f.status()).bindings[0].pairing.active).toBe(true);
    expect(await readFile(f.target)).toEqual(f.oldBinary);
    offer.end();
    expect((await f.status()).bindings[0].pairing.active).toBe(false);
    f.lines.length = 0;
    await f.update({ automatic: true });
    expect(f.restarts()).toBe(1);
    expect(await readFile(f.target)).toEqual(f.newBinary);
    expect(f.lines.join()).toContain("connector_update_operation_ok");
    await f.preserved();
  } finally { await f.close(); }
}, 30000);
