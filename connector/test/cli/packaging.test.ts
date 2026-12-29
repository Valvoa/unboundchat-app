// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { readFile } from "node:fs/promises";
import { runCli, VERSION } from "../../src/cli/main";
import { renderUnit, install, type Execute } from "../../src/cli/install";
import { parseArgs } from "../../src/cli/args";
import { mkdtemp, rm } from "node:fs/promises";
import { join } from "node:path";

const packaging = new URL("../../packaging/", import.meta.url).pathname;

test("user units drop only the two options a default Ubuntu user manager refuses; system units keep all", () => {
  const config = { dataDir: "/data", listen: { host: "127.0.0.1", port: 8787 } };
  const user = renderUnit(config, "/config.json", "/connector", false, false);
  const system = renderUnit(config, "/config.json", "/connector", true, false);
  for (const option of ["PrivateDevices", "ProtectKernelModules"]) {
    expect(user).not.toContain(`${option}=`);
    expect(system).toContain(`${option}=true`);
  }
  for (const option of ["ProtectSystem=strict", "ProtectHome=read-only", "PrivateTmp=true", "ProtectKernelTunables=true", "ProtectControlGroups=true", 'ReadWritePaths="/data"']) {
    expect(user).toContain(option);
    expect(system).toContain(option);
  }
  expect(user).toContain("ReadWritePaths=-%h/.hermes");
  for (const option of ["UMask=0077", "NoNewPrivileges=true", "RestrictSUIDSGID=true", "RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6"]) {
    expect(user).toContain(option);
    expect(system).toContain(option);
  }
});

for (const failure of ["inactive", "probe_timeout", "start_failed", "start_timeout"] as const) test(`install never claims success after ${failure}`, async () => {
  const root = await mkdtemp(join(import.meta.dir, ".start-check-"));
  const lines: string[] = [], calls: string[][] = [];
  const config = { dataDir: join(root, "data"), listen: { host: "127.0.0.1", port: 8787 }, e2e: { port: 8788, tlsKey: "/key", tlsCert: "/cert" } };
  const timedOut = failure.endsWith("timeout");
  const run: Execute = async argv => {
    calls.push([...argv]);
    if (argv.includes("is-active")) return { code: 3, stdout: "", timedOut: failure === "probe_timeout" };
    if (argv.includes("enable") && argv.includes("unbound-connector.service") && failure.startsWith("start_")) return { code: 1, stdout: "", timedOut };
    return { code: 0, stdout: "Linger=yes" };
  };
  try {
    await expect(install(parseArgs(["install", "--user"]), config, join(root, "config.json"), line => lines.push(line), root, "/connector", run)).rejects.toThrow("systemctl --user status unbound-connector.service");
    expect(lines.join("\n")).toContain(`connector_install_service_${timedOut ? "timed_out" : "failed"}`);
    expect(lines.join("\n")).toContain('"errorCode":');
    expect(lines.join("\n")).not.toContain("Installed and started");
    if (!failure.startsWith("start_")) expect(calls.filter(argv => argv.includes("is-active")).length).toBeGreaterThan(0);
  } finally { await rm(root, { recursive: true, force: true }); }
});

test("install dry-run retains the shipped system policy and adds optional binding auth", async () => {
  const out: string[] = [];
  expect(await runCli(["install", "--system", "--dry-run"], {
    executable: "/usr/local/bin/unbound-connector", stdout: s => out.push(s), stderr: () => {},
  })).toBe(0);
  const text = out.join("\n");
  const unit = text.slice(text.indexOf("[Unit]"), text.indexOf("Dedicated system user:")).trimEnd() + "\n";
  const shipped = await readFile(packaging + "unbound-connector.service", "utf8");
  // The generic packaging asset predates mixed bindings; the CLI adds only
  // their optional private environment input to that unchanged system policy.
  expect(unit).toBe(shipped.replace("UMask=0077", "EnvironmentFile=-/etc/unbound-connector/openclaw.env\nUMask=0077"));
});

test("shell scripts have valid syntax; installer dry-run does not run downloads", async () => {
  const syntax = Bun.spawn(["bash", "-n", packaging + "install.sh", packaging + "build.sh"], { stdout: "pipe", stderr: "pipe" });
  expect(await syntax.exited).toBe(0);
  const dry = Bun.spawn(["sh", packaging + "install.sh", "--version", "1.2.3", "--user", "--dry-run"], { stdout: "pipe", stderr: "pipe" });
  const output = await new Response(dry.stdout).text();
  expect(await dry.exited).toBe(0);
  expect(output).toContain("connector/v1.2.3/");
  expect(output).toContain(process.env.HOME + "/.local/bin/unbound-connector");
  expect(output).toContain("SHA256");
  expect(output).toContain("DRY RUN: Installed Unbound Connector 1.2.3.");
});

test("release version is read from the package by --version", async () => {
  const output: string[] = [];
  expect(VERSION).toBe("0.3.13");
  expect(await runCli(["--version"], { stdout: s => output.push(s) })).toBe(0);
  expect(output).toEqual(["unbound-connector 0.3.13"]);
});

test("manual installer accepts --pair without echoing the code, even in dry run", async () => {
  const canary = "private-pairing-code-canary";
  const dry = Bun.spawn(["sh", packaging + "install.sh", "--user", "--pair", canary, "--dry-run"], { stdout: "pipe", stderr: "pipe" });
  const [stdout, stderr, status] = await Promise.all([new Response(dry.stdout).text(), new Response(dry.stderr).text(), dry.exited]);
  expect(status).toBe(0);
  expect(stdout + stderr).not.toContain(canary);
  expect(stdout).toContain("manual pairing");
  expect(stdout).toContain("DRY RUN: Installed Unbound Connector 0.1.0.");
});

// JSON imports are bundled by Bun; the executable must need no package files.
test("compiled executable shares its embedded version with status and doctor", async () => {
  const { mkdtemp, rm, writeFile } = await import("node:fs/promises");
  const { join } = await import("node:path");
  const root = await mkdtemp(join(import.meta.dir, ".compiled-"));
  const binary = join(root, "connector"), config = join(root, "config.json");
  let serving: ReturnType<typeof Bun.spawn> | undefined;
  async function invoke(args: string[]) {
    const child = Bun.spawn([binary, ...args], { cwd: root, stdout: "pipe", stderr: "pipe" });
    const [stdout, stderr, code] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
    return { stdout, stderr, code };
  }
  try {
    const build = Bun.spawn(["bun", "build", "--compile", "--minify", "--no-compile-autoload-dotenv", "--no-compile-autoload-bunfig", "src/cli/main.ts", "--outfile", binary], { cwd: new URL("../../", import.meta.url).pathname, stdout: "pipe", stderr: "pipe" });
    const buildErrors = new Response(build.stderr).text();
    await new Response(build.stdout).text();
    expect(await build.exited, await buildErrors).toBe(0);
    expect((await invoke(["--version"])).stdout).toContain(`unbound-connector ${VERSION}`);
    const { createServer } = await import("node:net");
    const port = await new Promise<number>((resolve, reject) => {
      const server = createServer(); server.once("error", reject);
      server.listen(0, "127.0.0.1", () => {
        const address = server.address();
        if (!address || typeof address === "string") { server.close(); reject(Error("test_port_unavailable")); return; }
        server.close(error => error ? reject(error) : resolve(address.port));
      });
    });
    await writeFile(config, JSON.stringify({ dataDir: join(root, "data"), listen: { host: "127.0.0.1", port } }));
    const service = Bun.spawn([binary, "serve", "--dev-plaintext", "--config", config], { cwd: root, stdout: "pipe", stderr: "pipe" });
    serving = service;
    const reader = service.stdout.getReader();
    await reader.read();
    const status = await invoke(["status", "--config", config]);
    expect(status.code, status.stderr).toBe(0);
    expect(status.stdout).toContain(`Unbound Connector ${VERSION}`);
    const doctor = await invoke(["doctor", "--config", config]);
    expect(doctor.stdout).toContain(`Unbound Connector ${VERSION}`);
    await reader.cancel();
  } finally {
    if (serving) { serving.kill(); await serving.exited; }
    await rm(root, { recursive: true, force: true });
  }
}, 30000);

// Long-answer splitting cuts an unbreakable run with Intl.Segmenter. Run it in
// an executable built like the release, so a runtime without full ICU fails
// here instead of cutting inside a grapheme in production.
test("a compiled executable splits long text only at grapheme boundaries", async () => {
  const { mkdtemp, rm } = await import("node:fs/promises");
  const { join } = await import("node:path");
  const root = await mkdtemp(join(import.meta.dir, ".compiled-"));
  const binary = join(root, "long-text");
  try {
    const build = Bun.spawn(["bun", "build", "--compile", "--minify", "--no-compile-autoload-dotenv", "--no-compile-autoload-bunfig", "test/cli/long-text-compiled.fixture.ts", "--outfile", binary], { cwd: new URL("../../", import.meta.url).pathname, stdout: "pipe", stderr: "pipe" });
    const [, buildErrors, built] = await Promise.all([new Response(build.stdout).text(), new Response(build.stderr).text(), build.exited]);
    expect(built, buildErrors).toBe(0);
    const run = Bun.spawn([binary], { cwd: root, stdout: "pipe", stderr: "pipe" });
    const [stdout, stderr, code] = await Promise.all([new Response(run.stdout).text(), new Response(run.stderr).text(), run.exited]);
    expect(code, stderr).toBe(0);
    expect(JSON.parse(stdout)).toEqual({
      family: { lengths: [9992, 408], whole: true },
      flag: { lengths: [9996, 404], whole: true },
      accent: { lengths: [9998, 402], whole: true },
    });
  } finally {
    await rm(root, { recursive: true, force: true });
  }
}, 30000);
