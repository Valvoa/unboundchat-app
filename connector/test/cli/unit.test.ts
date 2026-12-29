// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { chmod, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { refreshInstalledUnit, renderUnit } from "../../src/cli/install";

const paths = [
  { path: "/home/operator", command: "/home/operator", scalar: "/home/operator" },
  { path: "/home/a b$c%d", command: "/home/a b$$c%%d", scalar: "/home/a b$c%%d" },
];
for (const system of [false, true]) for (const openclaw of [false, true]) for (const p of paths) {
  test(`unit golden: ${system ? "system" : "user"} ${openclaw ? "OpenClaw" : "Hermes"} ${p.path}`, () => {
    const unit = renderUnit({
      dataDir: p.path + "/data", listen: { host: "127.0.0.1", port: 8787 },
      bootPairFile: p.path + "/boot.json",
      ...(openclaw ? { engine: { kind: "openclaw" as const, gatewayUrl: "ws://127.0.0.1:18789/" } } : {}),
    }, p.path + "/config.json", p.path + "/connector", system, true);
    expect(unit).toBe(`[Unit]
Description=Unbound Connector
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
${system ? "User=unbound-connector\nGroup=unbound-connector\n" : ""}ExecStart=${p.path === "/home/operator" ? "" : "/usr/bin/env "}"${p.command}/connector" serve --config "${p.command}/config.json" --allow-remote --boot-pair "${p.command}/boot.json"
${system ? "" : "Environment=\"PATH=%h/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\"\n"}EnvironmentFile=-${p.scalar}/openclaw.env
UMask=0077
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=read-only
PrivateTmp=true
${system ? "PrivateDevices=true\n" : ""}ProtectKernelTunables=true
${system ? "ProtectKernelModules=true\n" : ""}ProtectControlGroups=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
ReadWritePaths="${p.scalar}/data"
${!system && !openclaw ? "ReadWritePaths=-%h/.hermes\n" : ""}Restart=on-failure
RestartSec=5
TimeoutStopSec=30
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=${system ? "multi-user.target" : "default.target"}
`);
  });
}

const analyze = Bun.which("systemd-analyze");
for (const system of [false, true]) test(`existing unit refresh scopes configured homes and preserves boot input (system=${system})`, () => {
  const old = { dataDir: "/data", listen: { host: "127.0.0.1", port: 8787 }, bootPairFile: "/data/boot-pair.json" };
  const config = { ...old, hermes: { home: "/srv/hermes", profileHomes: { work: "/srv/work" } } };
  const unit = renderUnit(old, "/config/config.json", "/connector", system, true).replace(/^EnvironmentFile=.*\n/m, "");
  const refreshed = refreshInstalledUnit(unit, config, "/config/config.json", system);
  expect(refreshed.match(/^ExecStart=.*$/m)?.[0]).toBe(unit.match(/^ExecStart=.*$/m)?.[0]);
  expect(refreshed).toContain("EnvironmentFile=-/config/openclaw.env\n");
  expect(refreshed).toContain('ReadWritePaths="-/srv/hermes" "-/srv/work"\n');
  expect(refreshed).not.toContain("ReadWritePaths=-%h/.hermes");
  expect(refreshInstalledUnit(refreshed, config, "/config/config.json", system)).toBe(refreshed);
});
test("environment filenames with glob characters name only the private auth file", () => {
  const unit = renderUnit({ dataDir: "/data", listen: { host: "127.0.0.1", port: 8787 },
    engine: { kind: "openclaw", gatewayUrl: "ws://127.0.0.1:18789/" },
  }, '/home/a[b]*?\\c/config.json', "/connector", false, false);
  expect(unit).toContain(String.raw`EnvironmentFile=-/home/a\[b]\*\?\\c/openclaw.env` + "\n");
});
if (!analyze) console.info("SKIP systemd unit parser verification: systemd-analyze is absent.");
test.skipIf(!analyze)("systemd parses generated user/system units and preserves literal environment paths", async () => {
  const root = await mkdtemp(join(import.meta.dir, ".units-"));
  try {
    for (const system of [false, true]) for (const special of [false, true]) for (const openclaw of [false, true]) {
      const dir = join(root, special ? 'a b$c%d"e\\f' : "ordinary");
      await mkdir(dir, { recursive: true });
      // verify checks executable existence as well as parsing the unit.
      const executable = join(dir, "connector");
      await writeFile(executable, "#!/bin/sh\nexit 0\n"); await chmod(executable, 0o755);
      const file = join(root, "unbound-connector.service");
      await writeFile(file, renderUnit({ dataDir: dir, listen: { host: "127.0.0.1", port: 8787 }, hermes: { home: dir, profileHomes: { work: join(dir, "work") } },
        ...(openclaw ? { engine: { kind: "openclaw" as const, gatewayUrl: "ws://127.0.0.1:18789/" } } : {}),
      }, join(dir, "config.json"), executable, system, false));
      const child = Bun.spawn([analyze!, "verify", "--man=no", "--generators=no", file], {
        env: { SYSTEMD_LOG_LEVEL: "debug", SYSTEMD_LOG_TARGET: "console" }, stdout: "pipe", stderr: "pipe",
      });
      const [stdout, stderr, code] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
      const output = stdout + stderr;
      expect(output.split("\n").filter(line => line.includes(file + ":") || line.includes("unbound-connector.service: Command"))).toEqual([]);
      // verify can exit zero even when EnvironmentFile was ignored.
      expect(output.split("\n").filter(line => line.includes("EnvironmentFile= path is not absolute"))).toEqual([]);
      expect(output.split("\n").filter(line => line.trimStart().startsWith("EnvironmentFile:")).map(line => line.trim())).toEqual([`EnvironmentFile: -${dir}/openclaw.env`]);
      expect(code).toBe(0);
    }
  } finally { await rm(root, { recursive: true, force: true }); }
});
