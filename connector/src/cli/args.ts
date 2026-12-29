// SPDX-License-Identifier: MIT
import type { UpdateFailureDiagnostic } from "./update-failure";

export class CliError extends Error {
  constructor(
    message: string,
    readonly exitCode = 1,
    readonly errorCode?: string,
    readonly diagnostic?: UpdateFailureDiagnostic,
  ) { super(message); }
}

export interface Arguments {
  command: string;
  releaseVersion?: string;
  allowDowngrade?: boolean;
  noAutoUpdate?: boolean;
  autoUpdateOnly?: boolean;
  automatic?: boolean;
  check?: boolean;
  engine?: "hermes" | "openclaw";
  openclawUrl?: string;
  openclawTokenFile?: string;
  kind?: "hermes" | "openclaw";
  url?: string;
  operands: string[];
  config?: string;
  listen?: string;
  dataDir?: string;
  allowRemote: boolean;
  devPlaintext?: boolean;
  bootPair?: string;
  code?: string;
  system: boolean;
  dryRun: boolean;
  json: boolean;
  lines: number;
}

export const HELP = `unbound-connector <command> [options]

Commands:
  serve                     Run in the foreground (also --serve)
  install [--user|--system]  Install service, or update an existing installation
  bindings list             List agent bindings
  bindings add <profile> [--json]
                            Create one-time Hermes enrollment (JSON contains secrets)
  bindings add --kind openclaw --url ws://127.0.0.1:PORT [profile]
                            Connect an OpenClaw Gateway
  bindings mcp <id>         Print/write the Hermes MCP config
  bindings remove <id>      Remove a binding
  pair --code CODE          Pair through an app-reserved hosted mailbox
  pair                      Pair an app with a one-time QR and confirm its SAS
  status [--json]           Read the running service's live status
  logs [-n N]               Show recent content-free core logs (default 50)
  doctor                    Check local setup
  update [--version X.Y.Z]   Verify and atomically update; keep pairing
  version                   Show version
  help                      Show this help

Options:
  --no-auto-update          Disable automatic updates (install; persisted)
  --version X.Y.Z           Select update release (default: latest)
  --allow-downgrade         Allow an explicitly selected older release
  --engine hermes|openclaw   Select the local engine for install/pair
  --openclaw-url URL        Override the loopback Gateway URL
  --openclaw-token-file PATH Read Gateway token privately at install time
  --config PATH             Override config file
  --listen HOST:PORT        Override listen address (IPv6: [::1]:8787)
  --data-dir PATH           Override data directory
  --allow-remote            Explicitly allow a non-loopback listener
  --boot-pair PATH          Import private hosted boot input once (serve only)
  --dev-plaintext           Development only: allow the legacy plaintext app port
  --dry-run                 Print install files and actions without writing

Exit codes: 0 success; 1 operation failed/service unavailable; 2 bad arguments
or config; 3 doctor found a FAIL. WARN checks alone return 0.
Update failures: 10 download; 11 verification; 12 prepare/replace; 13 restart;
14 health; 15 rollback; 16 commit/cleanup; 17 version/downgrade refusal.
`;

export function parseArgs(argv: readonly string[], uid = process.getuid?.()): Arguments {
  const result: Arguments = { command: "help", operands: [], allowRemote: false,
    system: false, dryRun: false, json: false, lines: 50 };
  const words: string[] = [], seen = new Set<string>();
  for (let i = 0; i < argv.length; i++) {
    let word = argv[i]!;
    if (word === "--serve") word = "serve";
    if (word === "--help" || word === "-h") word = "help";
    if (word === "--version" && argv.length === 1) word = "version";
    if (!word.startsWith("-")) { words.push(word); continue; }
    const allowed = ["--auto-update-only", "--no-auto-update", "--automatic", "--version", "--allow-downgrade", "--check", "--config", "--listen", "--data-dir", "--allow-remote", "--system", "--user", "--dry-run", "--json", "-n", "--kind", "--url", "--dev-plaintext", "--boot-pair", "--code", "--engine", "--openclaw-url", "--openclaw-token-file"];
    if (!allowed.includes(word) || seen.has(word)) throw new CliError("Unknown or repeated option. See help.", 2);
    seen.add(word);
    if (["--version", "--config", "--listen", "--data-dir", "-n", "--kind", "--url", "--boot-pair", "--code", "--engine", "--openclaw-url", "--openclaw-token-file"].includes(word)) {
      const value = argv[++i];
      if (!value || value.startsWith("--")) throw new CliError("Option needs a value. See help.", 2);
      if (word === "--version") {
        if (!/^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$/.test(value)) throw new CliError("Version must be X.Y.Z.", 2);
        result.releaseVersion = value;
      }
      if (word === "--engine") {
        if (value !== "hermes" && value !== "openclaw") throw new CliError("Engine must be hermes or openclaw.", 2);
        result.engine = value;
      }
      if (word === "--openclaw-url") result.openclawUrl = value;
      if (word === "--openclaw-token-file") result.openclawTokenFile = value;
      if (word === "--kind") {
        if (value !== "hermes" && value !== "openclaw") throw new CliError("Binding kind must be hermes or openclaw.", 2);
        result.kind = value;
      }
      if (word === "--code") result.code = value;
      if (word === "--boot-pair") result.bootPair = value;
      if (word === "--url") result.url = value;
      if (word === "--config") result.config = value;
      if (word === "--listen") result.listen = value;
      if (word === "--data-dir") result.dataDir = value;
      if (word === "-n") {
        if (!/^\d+$/.test(value) || +value < 1 || +value > 10000) throw new CliError("Log count must be 1–10000.", 2);
        result.lines = +value;
      }
    } else {
      if (word === "--allow-downgrade") result.allowDowngrade = true;
      if (word === "--no-auto-update") result.noAutoUpdate = true;
      if (word === "--auto-update-only") result.autoUpdateOnly = true;
      if (word === "--automatic") result.automatic = true;
      if (word === "--check") result.check = true;
      if (word === "--allow-remote") result.allowRemote = true;
      if (word === "--system") result.system = true;
      if (word === "--dry-run") result.dryRun = true;
      if (word === "--json") result.json = true;
      if (word === "--dev-plaintext") result.devPlaintext = true;
    }
  }
  result.command = words.shift() ?? "help";
  result.operands = words;
  const command = result.command;
  // Internal, timer-only migration: never route into install/update/restart.
  if (result.autoUpdateOnly && (command !== "install" || result.system || result.dryRun || result.check || result.code || result.noAutoUpdate || result.engine || result.openclawUrl || result.openclawTokenFile || result.listen || result.dataDir)) throw new CliError("Timer migration requires an existing user installation.", 2, "auto_update_migration_invalid");
  if (result.noAutoUpdate && command !== "install" || result.automatic && (command !== "update" || result.releaseVersion || result.allowDowngrade)) throw new CliError("Automatic update options are not valid for this command.", 2);
  if (command === "update" && (result.listen || result.dataDir)) throw new CliError("Update keeps existing settings. Edit config separately.", 2);
  if ((result.releaseVersion || result.allowDowngrade) && command !== "update" || result.allowDowngrade && !result.releaseVersion || result.check && command !== "install") throw new CliError("Release options require update; downgrade needs --version.", 2);
  if ((result.engine || result.openclawUrl || result.openclawTokenFile) && !(command === "install" || command === "pair" && result.code) || (result.openclawUrl || result.openclawTokenFile) && result.engine !== "openclaw" || result.openclawTokenFile && command === "pair" && !result.code) throw new CliError("Engine options require install or pair --code; OpenClaw options require --engine openclaw.", 2);
  if (result.code && (!["install", "pair"].includes(command) || result.dryRun)) throw new CliError("--code requires install or pair without --dry-run.", 2);
  if (result.bootPair && (command !== "serve" || result.devPlaintext)) throw new CliError("--boot-pair requires encrypted serve.", 2);
  if (result.devPlaintext && command !== "serve") throw new CliError("--dev-plaintext is only valid for serve.", 2);
  if (!["serve", "install", "bindings", "pair", "status", "logs", "doctor", "update", "version", "help"].includes(command)) throw new CliError("Unknown command. See help.", 2);
  if (command === "bindings") {
    const [action, value] = words;
    if (action === "add" && result.kind === "openclaw" && words.length === 1) words.push("openclaw");
    if (!(action === "list" && words.length === 1) &&
        !(["add", "remove", "mcp"].includes(action ?? "") && words.length === 2 && words[1] && !/[\x00-\x1f\x7f]/.test(words[1]!))) throw new CliError("Use bindings list|add <profile>|add --kind openclaw --url ws://127.0.0.1:PORT [profile]|remove <id>|mcp <id>.", 2);
    if ((result.kind || result.url) && action !== "add" || result.url && result.kind !== "openclaw" || result.kind === "openclaw" && !result.url) throw new CliError("OpenClaw needs --kind openclaw --url ws://127.0.0.1:PORT.", 2);
  } else if (result.kind || result.url || words.length) throw new CliError("Unexpected argument. See help.", 2);
  if ((seen.has("--user") && seen.has("--system")) ||
      (seen.has("--dry-run") && command !== "install") ||
      (["--system", "--user"].some(o => seen.has(o)) && !["install", "update"].includes(command)) ||
      (result.json && command !== "status" && !(command === "bindings" && words[0] === "add" && result.kind !== "openclaw")) || (seen.has("-n") && command !== "logs")) throw new CliError("Option is not valid for this command. See help.", 2);
  // The migration advice is `sudo unbound-connector update`. Explicit user or
  // config selection still wins, including a root-owned user installation.
  if (command === "update" && uid === 0 && !seen.has("--user") && !result.config) result.system = true;
  return result;
}
