// SPDX-License-Identifier: MIT
import { readFile } from "node:fs/promises";
import { autoUpdateAdvice, autoUpdateStatus, cloudConfig, ensureAutoUpdate, migrateUserAutoUpdate, userAutoUpdateInstallation } from "./auto-update";
import { update, executeUpdate } from "./update";
import { readUpdateDiagnostic } from "./update-failure";
import { existsSync } from "node:fs";
import { homedir, userInfo } from "node:os";
import { hermesRestartHint, hermesServiceHint, installerGatewayRecovery, recoverHermesGateway, type GatewayRecovery, type GatewayLogFields } from "./hermes-gateway";
import { resolveHermesBinary, HERMES_NOT_FOUND } from "../core/hermes-binary";
import { assertManualPairingUncommitted } from "./manual-pairing-state";
import { manualBootInput, type ManualPairingFetch } from "./manual-pairing";
import { ENROLLMENT_UNKNOWN_MESSAGE, HOSTED_BINDING_REMOVED_MESSAGE } from "../e2e/hosted-runtime";
import { logProtocolClockSkew, ProtocolClockSkewError } from "../e2e/protocol-time";
import { bootErrorReason } from "../e2e/boot-pairing";
import { join } from "node:path";
import { printHermesPhoneConfig, writeHermesPhoneConfig } from "../mcp/config";
import { createInterface } from "node:readline/promises";
import type { ConnectorCore } from "../core/api";
import { CliError, HELP, parseArgs } from "./args";
import { awaitingPairing, defaultPaths, loadConfig, privateDirectory } from "./config";
import { lingerAdvice, warnUserLinger } from "./linger";
import { liveStatus, openControl, waitForShutdown } from "./control";
import { doctor, openclawApprovalCommand } from "./doctor";
import { install, installPublication, replacePrivate, execute, InstallActionError, type Execute } from "./install";
import type { PairingProvider } from "./pairing";
import { ControlPairingProvider } from "../e2e/cli-provider";
import { VERSION } from "../version";
export { VERSION } from "../version";
export interface CliDependencies {
  core?: ConnectorCore;
  request?: ManualPairingFetch;
  shutdown?: AbortSignal;
  which?: (name: string) => string | null;
  execute?: Execute;
  gatewayRecovery?: GatewayRecovery;
  confirm?: (question: string) => Promise<boolean>;
  pairing?: PairingProvider;
  renderQr?: (payload: string) => string | undefined;
  home?: string;
  executable?: string;
  stdout?: (text: string) => void;
  stderr?: (text: string) => void;
}

function shellQuote(value: string): string {
  return /^[a-zA-Z0-9_./:@=-]+$/.test(value) ? value : `'${value.replaceAll("'", "'\\''")}'`;
}
function plain(value: string): string { return value.replace(/[\x00-\x1f\x7f-\x9f]/g, "?"); }
async function confirm(question: string): Promise<boolean> {
  if (!process.stdin.isTTY || !process.stdout.isTTY) return false;
  const input = createInterface({ input: process.stdin, output: process.stdout });
  try { return /^(?:y|yes)$/i.test((await input.question(`${question} [y/N] `)).trim()); }
  finally { input.close(); }
}

export async function runCli(argv: readonly string[], deps: CliDependencies = {}): Promise<number> {
  const cliStarted = performance.now();
  const out = deps.stdout ?? console.log;
  const err = deps.stderr ?? console.error;
  const run = deps.execute ?? execute;
  const which = deps.which;
  const core = () => {
    if (!deps.core) throw new CliError("Core runtime is not linked. See the integration note in README.md.");
    return deps.core;
  };
  let openclawInstall = false;
  try {
    const args = parseArgs(argv);
    if (args.command === "update" && args.system && !args.config && !existsSync(defaultPaths(true).config) && existsSync(cloudConfig)) args.config = cloudConfig;
    openclawInstall = args.engine === "openclaw";
    if (args.command === "help") { out(HELP); return 0; }
    if (args.command === "version") { out(`unbound-connector ${VERSION}`); return 0; }
    let loaded: Awaited<ReturnType<typeof loadConfig>>;
    try { loaded = await loadConfig(args, deps.home); }
    catch (error) {
      if (args.command !== "doctor") throw error;
      out("FAIL config: Cannot use this config. Check its JSON, paths and loopback listen address."); return 3;
    }
    const { config, path } = loaded;
    if (args.autoUpdateOnly) {
      const installation = await userAutoUpdateInstallation(config, path, deps.home);
      if (!installation) throw new CliError("No matching user installation for timer migration.", 1, "auto_update_migration_install_missing");
      await ensureAutoUpdate(config, path, installation.target, false, installation.unit, run, out);
      return 0;
    }
    openclawInstall = config.engine?.kind === "openclaw" && ["install", "pair"].includes(args.command);
    if (openclawInstall) out(JSON.stringify({ code: "openclaw_install_started" }));
    const existingUnit = existsSync(defaultPaths(args.system || path === defaultPaths(true).config || path === cloudConfig, deps.home).unit);
    if (args.command === "update" || args.command === "install" && existingUnit && !args.code && !args.dryRun && !args.check) {
      if (args.engine || args.listen || args.dataDir || args.openclawTokenFile) throw new CliError("Update keeps existing settings. Edit config separately.", 2, "update_settings_refused");
      if (args.noAutoUpdate) {
        if (config.autoUpdate === undefined) {
          // Older parsers reject unknown config keys, including during health
          // probes and rollback. Prove support before persisting this new key.
          const system = args.system || path === defaultPaths(true).config || path === cloudConfig;
          const target = system ? "/usr/local/bin/unbound-connector" : join(deps.home ?? homedir(), ".local/bin/unbound-connector");
          let supportsPolicy = false;
          try {
            const previous = await run([target, "status", "--json", "--config", path, "--allow-remote"]);
            if (previous.timedOut) throw new CliError("Policy compatibility check timed out; config was kept.", 1, "auto_update_probe_timed_out");
            supportsPolicy = typeof JSON.parse(previous.stdout).autoUpdate?.enabled === "boolean";
          } catch (error) {
            if (error instanceof CliError) throw error;
            throw new CliError("Upgrade the installed connector before changing automatic updates; config was kept.", 1, "auto_update_upgrade_required");
          }
          if (!supportsPolicy) throw new CliError("Upgrade the installed connector before changing automatic updates; config was kept.", 1, "auto_update_upgrade_required");
        }
        const stored = JSON.parse(await readFile(path, "utf8"));
        await replacePrivate(path, JSON.stringify({ ...stored, autoUpdate: false }, null, 2) + "\n", 0o600);
        out(JSON.stringify({ code: "connector_auto_update_configured", enabled: false }));
        const system = args.system || path === defaultPaths(true).config || path === cloudConfig;
        await ensureAutoUpdate({ ...config, autoUpdate: false }, path, system ? "/usr/local/bin/unbound-connector" : join(deps.home ?? homedir(), ".local/bin/unbound-connector"), system, defaultPaths(system, deps.home).unit, run, out);
      }
      await update(args, path, out, deps.home, deps.execute ?? executeUpdate);
      return 0;
    }
    const installTarget = args.command === "install" ? process.env.CONNECTOR_INSTALL_TARGET : undefined;
    const expectedTarget = args.system ? "/usr/local/bin/unbound-connector" : join(deps.home ?? homedir(), ".local/bin/unbound-connector");
    if (installTarget && installTarget !== expectedTarget) throw new CliError("Invalid bootstrap installation target.", 2, "install_target_invalid");
    const executable = installTarget ?? deps.executable ?? process.execPath;
    async function installing(action: (publish?: () => Promise<void>) => Promise<void>) {
      const publication = installTarget && !args.dryRun ? await installPublication(deps.executable ?? process.execPath, installTarget, out) : undefined;
      let success = false;
      try { await action(publication?.publish); success = true; }
      finally { await publication?.finish(success); }
    }
    if (args.check) {
      if (args.code) assertManualPairingUncommitted(config);
      else if (existingUnit) throw new CliError("Existing installation needs update.", 1, "install_update_required");
      if (process.platform !== "linux" || args.system && process.getuid?.() !== 0) throw new CliError("Install requires Linux and the service owner.", 1, "install_owner_required");
      await install({ ...args, dryRun: true }, config, path, () => {}, deps.home, deps.executable ?? process.execPath, run);
      out(JSON.stringify({ code: "connector_install_preflight_ok" }));
      return 0;
    }
    if (args.code) {
      out(JSON.stringify({ code: "manual_pairing_started" }));
      try {
        assertManualPairingUncommitted(config);
        const input = await manualBootInput(args.code, deps.request);
        try {
          const hosted = { ...config, e2e: { ...(config.e2e?.witness ? { witness: config.e2e.witness } : {}), hosted: { url: input.setup.url.replace(/^https:/, "wss:"), binding: input.setup.binding, profile: config.engine?.kind === "openclaw" ? "openclaw" : "default" } }, bootPairFile: join(config.dataDir, "boot-pair.json") };
          await installing(publish => install(args, hosted, path, out, deps.home, executable, run, input, config, publish));
          if (config.engine?.kind !== "openclaw") {
            const log = (code: string, fields?: GatewayLogFields) => err(JSON.stringify({ code, ...fields }));
            const binary = resolveHermesBinary({ which, home: deps.home, log });
            await recoverHermesGateway(hosted.e2e.hosted.binding, hosted.e2e.hosted.profile, binary, out,
              deps.gatewayRecovery ?? installerGatewayRecovery(config.dataDir, run, log));
            const hint = await hermesServiceHint(hosted.e2e.hosted.profile, binary, run, log);
            if (hint) out(hint);
          }
          if (openclawInstall) out(JSON.stringify({ code: "openclaw_install_ok" }));
          out(JSON.stringify({ code: "manual_pairing_waiting" }));
          if (config.engine?.kind === "openclaw") out("If OpenClaw asks to approve this connector, run: openclaw devices list, then openclaw devices approve <requestId>. The app shows the exact command too.");
        } finally { input.secret = ""; delete input.candidate_token; }
      } catch (error) {
        const timedOut = error instanceof InstallActionError ? error.timedOut : error instanceof Error && error.name === "TimeoutError";
        err(JSON.stringify({ code: timedOut ? "manual_pairing_timed_out" : "manual_pairing_failed", errorCode: error instanceof InstallActionError ? timedOut ? "install_action_timed_out" : "install_action_failed" : timedOut ? "mailbox_timeout_unknown" : error instanceof CliError && error.errorCode ? error.errorCode : bootErrorReason(error), errorRuntimeType: error instanceof InstallActionError ? "InstallActionError" : error instanceof CliError ? "CliError" : "Error" }));
        logProtocolClockSkew(error, (code, count) => err(JSON.stringify({ code, count })));
        err(error instanceof ProtocolClockSkewError
          ? `Your server's clock and your phone's clock differ by about ${Math.round(error.clockSkewMs / 60000)} minutes. Fix the clock, then run the command again.`
          : error instanceof CliError && (error.errorCode === "pair_used" || error.errorCode?.startsWith("install_service_")) ? error.message :
          // A refused systemctl/account step fails the same way with a new code; name the cause.
          // In a su / sudo -u shell lingering alone is not enough: systemctl --user also needs XDG_RUNTIME_DIR.
          error instanceof InstallActionError && !error.timedOut
          ? `Pairing did not start: systemd could not set up the user service for this account. ${args.system ? "" : `Log in as this user directly (not through su or sudo -u) or run "${lingerAdvice(userInfo().username)}" and "export XDG_RUNTIME_DIR=/run/user/$(id -u)" first. `}Without systemd (a container or WSL), use the Docker image or "unbound-connector serve". Then tap "Pair this device" again in the app for a new command.` :
          'Pairing did not start. Tap "Pair this device" again in the app for a new command.');
        return 1;
      }
      return 0;
    }
    if (args.command === "install") {
      await installing(publish => install(args, config, path, out, deps.home, executable, run, undefined, config, publish));
      if (openclawInstall) out(JSON.stringify({ code: args.dryRun ? "openclaw_install_validated" : "openclaw_install_ok" }));
      return 0;
    }
    if (args.command === "serve") {
      const implementation = core();
      await privateDirectory(config.dataDir);
      let running: Awaited<ReturnType<ConnectorCore["startConnector"]>> | undefined;
      const close = await openControl(config.dataDir, () => {
        if (!running) throw new CliError("Service is starting.");
        return running.status();
      });
      try {
        await migrateUserAutoUpdate(config, path, deps.home, run, out);
        running = await implementation.startConnector(config);
        out("Connector started. Press Ctrl+C to stop.");
        await waitForShutdown(deps.shutdown);
      } finally { try { await running?.stop(); } finally { await close(); } }
      return 0;
    }
    if (args.command === "status") {
      const system = path === defaultPaths(true).config || path === cloudConfig;
      if (!args.json && process.platform === "linux" && !system) await warnUserLinger(run, out);
      const status = await liveStatus(config.dataDir);
      const autoUpdate = await autoUpdateStatus(config, system ? "/usr/local/bin/unbound-connector" : join(deps.home ?? homedir(), ".local/bin/unbound-connector"), defaultPaths(system, deps.home).unit, { run, system });
      const advice = autoUpdateAdvice(autoUpdate, system);
      if (advice && !args.json) out(advice);
      if (autoUpdate.active === null) err(JSON.stringify({ code: autoUpdate.probeTimedOut ? "connector_auto_update_status_timed_out" : "connector_auto_update_status_degraded", errorCode: autoUpdate.probeTimedOut ? "auto_update_timer_probe_timed_out" : "auto_update_timer_state_unknown", errorRuntimeType: autoUpdate.probeTimedOut ? "TimeoutError" : "Error" }));
      if (!args.json) out(`Auto-update: ${autoUpdate.enabled ? autoUpdate.installed ? autoUpdate.active === true ? "on" : autoUpdate.active === false ? "off (timer inactive)" : "unknown (timer state unavailable)" : "off (timer missing; run update once)" : "off"}; last result: ${autoUpdate.lastResult ? `${autoUpdate.lastResult.outcome}${autoUpdate.lastResult.errorCode ? ` (${autoUpdate.lastResult.errorCode})` : ""}${autoUpdate.lastResult.rollback ? `; rollback ${autoUpdate.lastResult.rollback}` : ""}` : "never run"}`);
      const hermes = status?.hermesBinary !== undefined ? status.hermesBinary : resolveHermesBinary({ which, home: deps.home, log: code => err(JSON.stringify({ code })) });
      if (!args.json && config.engine?.kind !== "openclaw") out(hermes ? `Hermes binary: ${plain(hermes)}` : HERMES_NOT_FOUND);
      if (!status && awaitingPairing(config)) {
        if (args.json) out(JSON.stringify({ code: "connector_not_paired", running: false, pairing: "not_paired", autoUpdate }));
        else out("Pairing: not paired yet (connector_not_paired). Now tap Pair this device in the app.");
        return 0;
      }
      if (!status) {
        if (args.json) out(JSON.stringify({ running: false, autoUpdate }));
        throw new CliError("Connector is not running. Start serve or check its systemd service.");
      }
      if (args.json) out(JSON.stringify({ ...status, autoUpdate }));
      else {
        out(`Unbound Connector ${plain(status.version)}\nUptime: ${Math.floor(status.uptimeMs / 1000)}s\nListen: ${plain(status.listenUrl)}\nStorage: ${status.storage.bytes} bytes`);
        for (const b of status.bindings) {
          if (b.pairing?.state === "enrollment_unknown") out(ENROLLMENT_UNKNOWN_MESSAGE);
          if (b.pairing?.state === "removed") out(HOSTED_BINDING_REMOVED_MESSAGE);
          out(`${plain(b.id)}  ${plain(b.profile)}  ${b.kind === "openclaw" ? `OpenClaw ${b.openclawState ?? "disconnected"}` : `Hermes ${b.hermesConnected ? "connected" : "disconnected"}`}  queued ${b.queuedToApp}/${b.queuedToHermes}`);
          if (b.kind === "openclaw") {
            out(`Gateway reachability: ${b.openclawReachability ?? "unknown"}; auth configured: ${b.openclawAuthConfigured ? "yes" : "no"}`);
            if (b.openclawState === "pairing_pending") {
              const command = openclawApprovalCommand(b);
              out(command ? `OpenClaw pairing pending. Run ${command}.` : "OpenClaw pairing pending; waiting for this connector’s request ID.");
              // Only the binding reserved by this installation can be approved
              // by install.sh; other bindings remain manual owner actions.
              if (command && config.engine?.kind === "openclaw" && config.e2e?.hosted?.binding === b.id) out(`OpenClaw install approval: ${command}`);
            }
          }
          const hint = await hermesRestartHint(b, hermes, run, (code, fields) => err(JSON.stringify({ code, ...fields })));
          if (hint) out(hint);
          if (b.pairing) { out(`Pairing: ${plain(b.pairing.state)}; witness: ${plain(b.pairing.witness)}`); b.pairing.devices.forEach(fp => out(plain(fp))); }
        }
      }
      return 0;
    }
    if (args.command === "doctor") return await doctor(config, out, which, run, path, deps.home, args.system || path === defaultPaths(true).config || path === cloudConfig);
    if (args.command === "pair") {
      const pairing = deps.pairing ?? new ControlPairingProvider();
      const payload = JSON.stringify(await pairing.payload(config.dataDir));
      out(payload);
      const qr = deps.renderQr?.(payload); if (qr) out(qr);
      await pairing.finish?.(config.dataDir, deps.confirm ?? confirm, deps.shutdown);
      out("Pairing finished.");
      return 0;
    }
    if (args.command === "logs") {
      const lines = await core().readLog(config.dataDir, args.lines);
      lines.forEach(line => out(plain(line))); return 0;
    }
    if (args.command === "bindings") {
      const [action, value] = args.operands;
      if (action === "list") {
        const bindings = await core().listBindings(config.dataDir);
        bindings.forEach(b => out(`${plain(b.id)}  ${plain(b.profile)}  ${b.kind}  ${plain(b.createdAt)}`));
        if (!bindings.length) out("No bindings. Use bindings add <profile>.");
      } else if (action === "remove") {
        await core().removeBinding(config.dataDir, value!); out("Binding removed.");
      } else if (action === "mcp") {
        const paths = writeHermesPhoneConfig(config.dataDir, value!);
        printHermesPhoneConfig(config.dataDir, value!, out);
        out(`MCP config: ${paths.configPath}`);
        out(`Private token export: ${paths.envPath}. Load it through this Hermes profile's secret source.`);
      } else if (args.kind === "openclaw") {
        const create = core().createOpenClawBinding;
        if (!create) throw new CliError("This core does not support OpenClaw bindings.");
        const binding = await create(config, value!, args.url!);
        out(`OpenClaw binding ${plain(binding.id)} created. Start serve, or wait for the running service to find it.`);
        out("If status shows pairing_pending: run openclaw devices list, then openclaw devices approve <requestId>.");
      } else {
        const created = await core().createBinding(config, value!);
        // Private provisioning output, like the existing one-time shell command.
        // Automation must not parse shell text or trigger an interactive restart.
        if (args.json) { out(JSON.stringify(created)); return 0; }
        const enroll = ["hermes", ...created.hermesEnrollArgs];
        const restart = ["hermes", "-p", value!, "gateway", "restart"];
        out("One-time enrollment command. Keep the token private; it is shown only now.");
        const enrollEnv = created.hermesEnrollEnv ?? {};
        const envPrefix = Object.entries(enrollEnv).map(([key, value]) => `${key}=${shellQuote(value)}`).join(" ");
        out([envPrefix, enroll.map(shellQuote).join(" ")].filter(Boolean).join(" ")); out(restart.map(shellQuote).join(" "));
        out("Keep serve running on this host. This command expires in 10 minutes and can be used once.");
        const hermes = resolveHermesBinary({ which, home: deps.home, log: code => out(JSON.stringify({ code })) });
        if (hermes) {
          out("Hermes was found. You can run the two commands now.");
          if (await (deps.confirm ?? confirm)("Run enrollment and restart Hermes now?")) {
            const started = performance.now();
            err(JSON.stringify({ code: "hermes_enrollment_started" }));
            let enrolled;
            try { enrolled = await run([hermes, ...created.hermesEnrollArgs], enrollEnv); }
            catch (error) {
              const timedOut = error instanceof Error && error.name === "TimeoutError";
              throw new CliError(timedOut ? "Hermes enrollment timed out. Its result is unknown; check the profile before retrying." : "Hermes enrollment failed. Check the profile; its output was hidden to protect the token.", 1, timedOut ? "hermes_enrollment_timed_out" : "hermes_enrollment_failed");
            }
            if (enrolled.timedOut) throw new CliError("Hermes enrollment timed out. Its result is unknown; check the profile before retrying.", 1, "hermes_enrollment_timed_out");
            if (enrolled.code !== 0) throw new CliError("Hermes enrollment failed. Check the profile; its output was hidden to protect the token.", 1, "hermes_enrollment_failed");
            err(JSON.stringify({ code: "hermes_enrollment_ok", elapsedMs: Math.round(performance.now() - started) }));
            const log = (code: string, fields?: GatewayLogFields) => err(JSON.stringify({ code, ...fields }));
            const recovered = await recoverHermesGateway(created.binding.id, value!, hermes, out,
              deps.gatewayRecovery ?? installerGatewayRecovery(config.dataDir, run, log), true);
            if (!recovered) return 1;
          }
        } else out(`${HERMES_NOT_FOUND}. Run these commands on its host.`);
      }
      return 0;
    }
    throw new CliError("Unknown command. See help.", 2);
  } catch (error) {
    if (openclawInstall || error instanceof CliError && error.errorCode) {
      const timedOut = error instanceof InstallActionError && error.timedOut || error instanceof Error && error.name === "TimeoutError" || error instanceof CliError && !!error.errorCode?.endsWith("_timed_out");
      const diagnostic = error instanceof CliError ? readUpdateDiagnostic(error) : undefined;
      err(JSON.stringify({ code: openclawInstall ? timedOut ? "openclaw_install_timed_out" : "openclaw_install_failed" : timedOut ? "cli_operation_timed_out" : "cli_operation_failed", errorCode: error instanceof CliError && error.errorCode ? error.errorCode : timedOut ? "openclaw_install_action_timed_out" : error instanceof CliError ? "openclaw_install_action_failed" : "openclaw_install_io_failed", errorRuntimeType: error instanceof InstallActionError ? "InstallActionError" : error instanceof CliError ? "CliError" : "Error", elapsedMs: Math.round(performance.now() - cliStarted), ...diagnostic }));
    }
    err(error instanceof CliError ? error.message : error instanceof Error && error.message === "e2e_tls_required" ? "E2E needs e2e.port, e2e.tlsKey and e2e.tlsCert in config. See connector/docs/e2e.md." : "Operation failed. Check permissions, config and service logs; run doctor for advice.");
    return error instanceof CliError ? error.exitCode : 1;
  }
}

if (import.meta.main) {
  const { connectorCore } = await import("../core/index");
  process.exitCode = await runCli(process.argv.slice(2), { core: connectorCore });
}
