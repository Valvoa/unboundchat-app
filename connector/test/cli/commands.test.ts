// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { runCli } from "../../src/cli/main";

async function invoke(args: string[]) {
  const out: string[] = [], err: string[] = [];
  const code = await runCli(args, { stdout: s => out.push(s), stderr: s => err.push(s) });
  return { code, out: out.join("\n"), err: err.join("\n") };
}

test("help and version work; bad commands and arguments return usage code 2", async () => {
  for (const args of [[], ["help"], ["--help"], ["version"], ["--version"]]) {
    expect((await invoke(args)).code).toBe(0);
  }
  for (const args of [["oops"], ["serve", "extra"], ["bindings"], ["bindings", "add"], ["bindings", "remove"], ["logs", "-n", "no"], ["status", "--oops"], ["version", "extra"]]) {
    expect((await invoke(args)).code).toBe(2);
  }
  expect((await invoke(["help"])).out).toContain("doctor");
});

test("install dry-run prints exact user config and hardened unit without side effects", async () => {
  const out: string[] = [];
  const code = await runCli(["install", "--dry-run", "--user"], {
    home: "/home/operator", executable: "/usr/local/bin/unbound-connector",
    stdout: s => out.push(s), stderr: () => {},
  });
  expect(code).toBe(0);
  const text = out.join("\n");
  expect(text).toContain("/home/operator/.config/unbound-connector/config.json");
  expect(text).toContain('"dataDir": "/home/operator/.local/share/unbound-connector"');
  expect(text).toContain("/home/operator/.config/systemd/user/unbound-connector.service");
  expect(text).toContain('ExecStart="/usr/local/bin/unbound-connector" serve --config "/home/operator/.config/unbound-connector/config.json"');
  expect(text).toContain('ReadWritePaths="/home/operator/.local/share/unbound-connector"');
  expect(text).toContain("ProtectSystem=strict\nProtectHome=read-only\nPrivateTmp=true");
  expect(text).not.toContain("PrivateDevices=");
  expect(text).not.toContain("ProtectKernelModules=");
  expect(text).toContain("WantedBy=default.target");
  expect(text).toContain("Service stays disabled until pairing is configured.");
  expect(text).not.toContain("enable --now");
  expect(text).not.toContain("User=unbound-connector");
  expect(text.slice(text.indexOf("[Unit]"), text.indexOf("systemctl --user daemon-reload")).trim()).toBe(`[Unit]
Description=Unbound Connector
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
ExecStart="/usr/local/bin/unbound-connector" serve --config "/home/operator/.config/unbound-connector/config.json"
Environment="PATH=%h/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
EnvironmentFile=-/home/operator/.config/unbound-connector/openclaw.env
UMask=0077
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=read-only
PrivateTmp=true
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
ReadWritePaths="/home/operator/.local/share/unbound-connector"
ReadWritePaths=-%h/.hermes
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=default.target`);
});

test("install system dry-run uses /etc, /var/lib, a dedicated user and system unit", async () => {
  const out: string[] = [];
  expect(await runCli(["install", "--system", "--dry-run"], {
    executable: "/usr/local/bin/unbound-connector", stdout: s => out.push(s), stderr: () => {},
  })).toBe(0);
  const text = out.join("\n");
  expect(text).toContain("/etc/unbound-connector/config.json");
  expect(text).toContain("/etc/systemd/system/unbound-connector.service");
  expect(text).toContain('"dataDir": "/var/lib/unbound-connector"');
  expect(text).toContain("User=unbound-connector\nGroup=unbound-connector");
  expect(text).toContain("NoNewPrivileges=true");
  expect(text).toContain("WantedBy=multi-user.target");
  expect(text).toContain("Service stays disabled until pairing is configured.");
  expect(text).not.toContain("enable --now");
});

test("every command rejects extra or wrong options with exit 2", async () => {
  for (const args of [
    ["serve", "--json"], ["install", "--json"], ["bindings", "list", "extra"],
    ["bindings", "add", "work", "--dry-run"], ["pair", "extra"], ["status", "extra"],
    ["logs", "-n", "0"], ["logs", "-n", "10001"], ["doctor", "--json"],
    ["update", "extra"], ["help", "extra"], ["install", "--user", "--system"],
    ["serve", "--config"], ["serve", "--listen", "127.0.0.1:8787", "--listen", "127.0.0.1:8788"],
  ]) expect((await invoke(args)).code).toBe(2);
});

test("binding options reject incomplete and misplaced OpenClaw flags", async () => {
  for (const args of [
    ["bindings", "add", "--kind", "unknown"],
    ["bindings", "add", "--kind", "openclaw"],
    ["bindings", "list", "--kind", "openclaw", "--url", "ws://127.0.0.1:1234"],
    ["bindings", "add", "work", "--url", "ws://127.0.0.1:1234"],
    ["serve", "--kind", "hermes"],
  ]) expect((await invoke(args)).code).toBe(2);
});
