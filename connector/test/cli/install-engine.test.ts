// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from "bun:test";
import { chmod, mkdir, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { renderUnit } from "../../src/cli/install";
import { runCli } from "../../src/cli/main";

const roots: string[] = [];
afterEach(async () => { for (const root of roots.splice(0)) await rm(root, { recursive: true, force: true }); });
async function fixture() {
  const root = await mkdtemp(join(import.meta.dir, ".engine-")); roots.push(root);
  const bin = join(root, "bin"); await mkdir(bin);
  return { root, bin };
}
async function shell(root: string, bin: string, args: string[] = []) {
  const child = Bun.spawn(["/bin/sh", new URL("../../packaging/install.sh", import.meta.url).pathname, "--user", "--dry-run", ...args], {
    env: { ...process.env, HOME: root, PATH: bin, OPENCLAW_CONFIG_PATH: "", OPENCLAW_STATE_DIR: "", HERMES_HOME: "" }, stdout: "pipe", stderr: "pipe",
  });
  const [out, err, code] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
  return { text: out + err, code };
}
async function cli(root: string, args: string[]) {
  const out: string[] = [];
  const code = await runCli(["install", "--user", ...args], { home: root, executable: "/connector", stdout: s => out.push(s), stderr: s => out.push(s), execute: async () => ({ code: 0, stdout: "" }) });
  return { code, text: out.join("\n") };
}
test("installer detects none, Hermes, OpenClaw, and refuses ambiguity", async () => {
  const { root, bin } = await fixture();
  for (const name of ["uname"]) await Bun.write(join(bin, name), "#!/bin/sh\ncase \"$1\" in -s) echo Linux;; -m) echo x86_64;; esac\n");
  await chmod(join(bin, "uname"), 0o755);
  expect((await shell(root, bin)).text).toContain("Engine: hermes");
  await writeFile(join(bin, "hermes"), "#!/bin/sh\nexit 0", { mode: 0o755 });
  expect((await shell(root, bin)).text).toContain("Engine: hermes");
  await writeFile(join(bin, "openclaw"), "#!/bin/sh\nexit 0", { mode: 0o755 });
  const both = await shell(root, bin);
  expect(both.code).toBe(2); expect(both.text).toContain("--engine hermes or --engine openclaw");
  expect((await shell(root, bin, ["--engine", "openclaw"])).code).toBe(0);
  await rm(join(bin, "hermes"));
  expect((await shell(root, bin)).text).toContain("Engine: openclaw");
  await rm(join(bin, "openclaw"));
  await mkdir(join(root, ".openclaw")); await writeFile(join(root, ".openclaw/openclaw.json"), "{}");
  expect((await shell(root, bin)).text).toContain("Engine: openclaw");
});
test("installer validates engine flags and never echoes token contents in dry run", async () => {
  const { root, bin } = await fixture();
  await writeFile(join(bin, "uname"), "#!/bin/sh\ncase \"$1\" in -s) echo Linux;; -m) echo x86_64;; esac", { mode: 0o755 });
  const token = join(root, "token"); await writeFile(token, "private-auth-canary");
  const dry = await shell(root, bin, ["--engine", "openclaw", "--openclaw-token-file", token]);
  expect(dry.code).toBe(0); expect(dry.text).not.toContain("private-auth-canary"); expect(dry.text).toContain("0600");
  expect((await shell(root, bin, ["--engine", "openclaw", "--openclaw-url", "ws://[::1]:18789"])).code).toBe(0);
  for (const args of [["--engine", "openclaw", "--openclaw-token-file", "--dry-run"], ["--engine", "bad"], ["--engine"], ["--engine", "hermes", "--openclaw-token-file", token], ["--openclaw-url", "ws://example.com:18789"], ["--openclaw-url", "ws://127.0.0.1:18789/?token=secret"], ["--engine", "openclaw", "--engine", "hermes"]]) {
    expect((await shell(root, bin, args)).code).toBe(2);
  }
});
test("OpenClaw config port and auth are private; token file takes precedence", async () => {
  const { root } = await fixture(); await mkdir(join(root, ".openclaw"));
  await writeFile(join(root, ".openclaw/openclaw.json"), JSON.stringify({ gateway: { port: 19876, auth: { mode: "token", token: "config-canary" } } }));
  const token = join(root, "token"); await writeFile(token, "file-canary\n");
  const result = await cli(root, ["--engine", "openclaw", "--openclaw-token-file", token]);
  expect(result.code).toBe(0);
  const configPath = join(root, ".config/unbound-connector/config.json");
  const config = await readFile(configPath, "utf8");
  expect(JSON.parse(config).engine).toEqual({ kind: "openclaw", gatewayUrl: "ws://127.0.0.1:19876/" });
  const envPath = join(root, ".config/unbound-connector/openclaw.env");
  expect((await stat(envPath)).mode & 0o777).toBe(0o600);
  expect(await readFile(envPath, "utf8")).toBe('UNBOUND_OPENCLAW_TOKEN="file-canary"\n');
  expect(await readFile(join(root, ".config/systemd/user/unbound-connector.service"), "utf8")).toContain(`EnvironmentFile=-${envPath}\n`);
  expect(config + result.text).not.toContain("file-canary"); expect(config + result.text).not.toContain("config-canary");
});

test("OpenClaw default URL, JSON5 password auth, missing auth and explicit overrides", async () => {
  const { root } = await fixture();
  let result = await cli(root, ["--engine", "openclaw", "--dry-run"]);
  expect(result.code).toBe(0); expect(result.text).toContain("ws://127.0.0.1:18789/");
  expect(result.text).toContain('"code":"openclaw_auth_missing"');
  await mkdir(join(root, ".openclaw"));
  await writeFile(join(root, ".openclaw/openclaw.json"), "{gateway: {port: 19000, auth: {mode: 'password', password: 'password-canary'},},}");
  result = await cli(root, ["--engine", "openclaw"]);
  expect(result.code).toBe(0); expect(result.text).not.toContain("password-canary");
  const envPath = join(root, ".config/unbound-connector/openclaw.env");
  expect(await readFile(envPath, "utf8")).toBe('UNBOUND_OPENCLAW_PASSWORD="password-canary"\n');
  await writeFile(join(root, ".openclaw/openclaw.json"), "malformed-private-config");
  const token = join(root, "token"); await writeFile(token, "explicit-canary");
  result = await cli(root, ["--engine", "openclaw", "--openclaw-url", "ws://[::1]:19999", "--openclaw-token-file", token, "--dry-run"]);
  expect(result.code).toBe(0); expect(result.text).toContain("ws://[::1]:19999/");
  expect(result.text).not.toContain("explicit-canary");
});

test("OpenClaw invalid config and token files fail with sanitized diagnostics", async () => {
  const { root } = await fixture(); await mkdir(join(root, ".openclaw"));
  const config = join(root, ".openclaw/openclaw.json");
  for (const text of ["private-malformed-canary", '{"gateway":{"port":70000}}']) {
    await writeFile(config, text);
    const result = await cli(root, ["--engine", "openclaw", "--dry-run"]);
    expect(result.code).toBe(2); expect(result.text).not.toContain(text);
    expect(result.text).toContain("openclaw_install_failed"); expect(result.text).toContain("errorRuntimeType");
  }
  await writeFile(config, "{}");
  expect((await cli(root, ["--engine", "openclaw", "--openclaw-token-file", join(root, "missing"), "--dry-run"])).code).toBe(2);
  const token = join(root, "token"); await writeFile(token, "private-canary\nINJECTED=yes");
  const result = await cli(root, ["--engine", "openclaw", "--openclaw-token-file", token, "--dry-run"]);
  expect(result.code).toBe(2); expect(result.text).not.toContain("private-canary");
});


test("EnvironmentFile paths keep literal dollars and escape systemd specifiers", () => {
  const unit = renderUnit({ dataDir: "/data", listen: { host: "127.0.0.1", port: 8787 }, engine: { kind: "openclaw", gatewayUrl: "ws://127.0.0.1:18789/" } }, "/home/a$b%c/config.json", "/connector", false, false);
  expect(unit).toContain('EnvironmentFile=-/home/a$b%%c/openclaw.env\n');
  expect(unit).toContain('--config "/home/a$$b%%c/config.json"');
});


test("OpenClaw service install timeout logs UNKNOWN separately from failure", async () => {
  const { root } = await fixture(), logs: string[] = [];
  const code = await runCli(["install", "--user", "--engine", "openclaw"], {
    home: root, stdout: s => logs.push(s), stderr: s => logs.push(s),
    execute: async () => ({ code: 1, stdout: "", timedOut: true }),
  });
  expect(code).toBe(1);
  expect(logs.join()).toContain('"code":"openclaw_install_timed_out"');
  expect(logs.join()).toContain('"errorRuntimeType":"InstallActionError"');
  expect(logs.join()).not.toContain('"code":"openclaw_install_failed"');
});
