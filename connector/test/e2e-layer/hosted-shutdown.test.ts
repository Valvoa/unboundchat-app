// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { delimiter, dirname, join } from "node:path";
import { fixture } from "../hardening/fixtures";
import { hostedMailbox } from "../support/hosted-mailbox";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import { canonical } from '../../src/e2e/crypto';
import { stockHermesEntryPoint, stockHermesFixtures } from "../helpers/stock-hermes";
const { MailboxTransport } = await import(new URL("../../../relay/src/mailbox/transport.ts", import.meta.url).href);

const originalMessage = MailboxTransport.prototype.message;

// OS scheduling is covered only by a generous subprocess smoke bound.
// The exact drain budget and shutdown ordering live in hosted-shutdown-steps.
const smokeShutdownMs = 10000;
const runtimes = [
  { name: "service PATH", native: null },
  { name: "stock v0.22.2", native: false },
  { name: "stock v0.22.5", native: true },
];
for (const runtime of runtimes) for (const starvedObserver of [false, true]) test.each(["subscription", "read", "erase", "auto_negotiation", "auto_subscription", "auto_read"])(`SIGTERM exits promptly with mailbox %s still awaiting its reply (${runtime.name}, starved observer=${starvedObserver})`, async phase => {
  const f = await fixture(), host = hostedMailbox(true, true, async (socket, frame) => {
    if (frame.type === 'add_auto_subscribe') {
      if (phase === 'auto_negotiation') { entered(); await held; return true; }
      socket.send(canonical(r7.RELAY_READY)); return true;
    }
    if (frame.type === 'add_auto_work_subscribe') {
      if (phase === 'auto_subscription') { entered(); await held; return true; }
      socket.send(canonical({ type: 'add_auto_work_ready', request_id: frame.request_id })); return true;
    }
    if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_packet_probe') {
      socket.send(canonical({type:'add_auto_rpc_result',request_id:frame.request_id,response:{type:'add_auto_packet_ready',revision:7}})); return true;
    }
    if (frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_terminal_probe') {
      socket.send(canonical({ type: 'add_auto_rpc_result', request_id: frame.request_id, response: { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' } })); return true;
    }
    if (phase === 'auto_read' && frame.type === 'add_auto_rpc' && frame.frame.type === 'add_auto_read_poll') {
      entered(); await held; return true;
    }
    return false;
  });
  let child: ReturnType<typeof Bun.spawn> | undefined;
  let recoveryServer: ReturnType<typeof Bun.serve> | undefined, recoveryPid: number | undefined, releaseRecovery: (() => void) | undefined;
  let release!: () => void, entered!: () => void;
  const held = new Promise<void>(resolve => release = resolve);
  const pending = new Promise<void>(resolve => entered = resolve);
  const receive = originalMessage;
  const hold = spyOn(MailboxTransport.prototype, "message").mockImplementation(async function (this: InstanceType<typeof MailboxTransport>, socket: any, message: string) {
    const frame = JSON.parse(message);
    if ((phase === "subscription" && frame.type === "add_code_work_subscribe") ||
        (phase === "read" && frame.type === "add_code_rpc" && frame.frame.type === "add_code_read_poll")) {
      entered(); await held; return;
    }
    return receive.call(this, socket, message);
  });
  if (phase === "erase") host.fault(async (_endpoint, frame) => {
    if (frame.type === "erase") { entered(); await held; return { type: "erased" }; }
  });
  try {
    let recoveryReady = Promise.resolve();
    let env: NodeJS.ProcessEnv = { PATH: process.env.PATH!, HOME: f.dir, NODE_EXTRA_CA_CERTS: join(f.dir, "ca.pem") };
    if (runtime.native !== null) {
      const { python, upstream } = stockHermesFixtures(Bun.env, runtime.native);
      let enteredRecovery!: () => void;
      recoveryReady = new Promise<void>(resolve => enteredRecovery = resolve);
      const heldRecovery = new Promise<void>(resolve => releaseRecovery = resolve);
      recoveryServer = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(request) {
        const pid = Number(new URL(request.url).searchParams.get("pid"));
        if (!Number.isSafeInteger(pid) || pid <= 0) throw Error("invalid_fixture_pid");
        recoveryPid = pid; enteredRecovery();
        await heldRecovery; return new Response(null, { status: 204 });
      } });
      // Hold Python bootstrap before stock imports. The helper is genuinely
      // alive while the add-code RPC is pending, without a startup-speed race.
      const hooks = join(f.dir, "python-hooks"); mkdirSync(hooks);
      writeFileSync(join(hooks, "sitecustomize.py"), `import http.client, os
connection = http.client.HTTPConnection('127.0.0.1', ${recoveryServer.port}, timeout=600)
connection.request('GET', '/recovery?pid=' + str(os.getpid()))
connection.getresponse().read()
connection.close()
`, { mode: 0o600 });
      const hermes = stockHermesEntryPoint(f.dir, python);
      env = { ...env, PATH: dirname(hermes) + delimiter + process.env.PATH!,
        PYTHONPATH: hooks + delimiter + upstream, PYTHONDONTWRITEBYTECODE: "1" };
    }
    host.box.provision({ binding: f.binding, connector: f.self.device, expires: Date.now() + 600000 });
    const registration = await WssMailboxClient.connect(host.url, f.binding, f.self, undefined, host.cert, "hosted");
    try { await registration.send({ type: "register", list: f.list }); await registration.receive(); }
    finally { await registration.close(); }
    f.store.put(f.binding, "boot_pair", "current", { state: "paired", secret: null, setup: { expires: Date.now() + 600000 } });
    f.store.put(f.binding, "boot_registered", "current", true);
    if (phase === "erase") f.store.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }), f.self);
    const exact = f.store.outgoing(f.binding, f.self.device.id);
    expect(exact.length).toBeGreaterThan(0);
    writeFileSync(join(f.dir, "e2e-wrapping.key"), f.key, { mode: 0o600 });
    const cert = join(f.dir, "ca.pem"), config = join(f.dir, "config.json");
    writeFileSync(cert, host.cert);
    writeFileSync(config, JSON.stringify({ dataDir: f.dir, listen: { host: "127.0.0.1", port: 0 },
      e2e: { hosted: { url: host.url, binding: f.binding, profile: "hardening" } } }));
    await f.closeEndpoint();
    child = Bun.spawn([process.execPath, "--no-env-file", join(import.meta.dir, "hosted-shutdown-observer.fixture.ts"), config], {
      env: { ...env, ...(phase.startsWith('auto_') ? { UNBOUND_TRUSTED_ADD_AUTO_ENABLED: 'true' } : {}) }, detached: true, stdout: "pipe", stderr: "pipe",
    });
    const receipt = new Response(child.stdout as ReadableStream<Uint8Array>).text();
    expect(await Promise.race([Promise.all([pending, recoveryReady]).then(() => "pending"), child.exited.then(() => "exited")])).toBe("pending");
    const signalSentAtMs = Date.now();
    child.kill("SIGTERM");
    if (starvedObserver) {
      // Deterministically reproduce a busy test runner observing timer callbacks
      // before child-exit callbacks. Shutdown ordering is asserted separately without wall time.
      const end = performance.now() + 1000;
      while (performance.now() < end) {}
    }
    let watchdog: ReturnType<typeof setTimeout> | undefined;
    let exit: number, output: string;
    try {
      [exit, output] = await Promise.race([Promise.all([child.exited, receipt]), new Promise<never>((_, reject) => {
        // Contain a hung subprocess independently of the step-contract test.
        watchdog = setTimeout(() => reject(Error("owned_child_survived_shutdown")), 10000);
      })]);
    } finally { clearTimeout(watchdog); }
    expect(exit).toBe(0);
    const timing = JSON.parse(output);
    await f.reopen();
    const logs = f.core.logs(1000).map(row => JSON.parse(row));
    expect(timing.code).toBe("hosted_shutdown_fixture_exit");
    // Preserve the measured phases even when a promptness assertion fails.
    console.log(JSON.stringify({ code: "hosted_shutdown_fixture_timing", phase, runtime: runtime.name, starvedObserver,
      signalToExitMs: timing.exitedAtMs - signalSentAtMs, stopMs: timing.stopMs,
      signalDeliveryMs: timing.signalAtMs - signalSentAtMs,
      exitAfterStopMs: timing.exitedAtMs - timing.signalAtMs - timing.stopMs,
      phases: logs.filter(row => row.code.startsWith("hosted_shutdown_") || row.code.startsWith("credentials_"))
        .map(row => ({ code: row.code, elapsedMs: row.at - signalSentAtMs, count: row.count })) }));
    expect(timing.signalAtMs).toBeGreaterThanOrEqual(signalSentAtMs);
    if (runtime.native === null && phase === "subscription" && !starvedObserver)
      expect(timing.exitedAtMs - signalSentAtMs).toBeLessThan(smokeShutdownMs);
    if (recoveryPid !== undefined) {
      expect(() => process.kill(recoveryPid!, 0)).toThrow();
      // Batching must preserve the complete durable cancellation diagnostics.
      for (const code of ["credentials_process_shutdown_started", "credentials_process_shutdown_ok",
        "credentials_command_cancelled", "credentials_helper_duration_ms", "credentials_command_duration_ms",
        "credentials_pool_recovery_cancelled", "credentials_pool_startup_recovery_cancelled"])
        expect(logs.filter(row => row.code === code)).toHaveLength(1);
      for (const code of ["credentials_error_type_exception", "credentials_cancelled"])
        expect(logs.filter(row => row.code === code)).toHaveLength(2);
    }
    expect(f.store.outgoing(f.binding, f.self.device.id).slice(0, exact.length)).toEqual(exact);
    for (const code of ["hosted_shutdown_started", "hosted_shutdown_ok", ...(phase === "erase"
      ? ["mailbox_erase_cancelled"] : ["hosted_shutdown_drain_timed_out", "hosted_shutdown_work_cancelled"])])
      expect(logs.filter(row => row.code === code)).toHaveLength(1);
    if (phase === "erase") {
      expect(logs.some(row => row.code === "mailbox_erase_backoff")).toBe(false);
      expect(f.store.pendingErases(f.binding, f.self.device.id, null)[0]?.erasedThrough).toBe(0);
    }
    if (runtime.native !== null) {
      for (const code of ["credentials_command_cancelled", "credentials_pool_recovery_cancelled", "credentials_pool_startup_recovery_cancelled", "credentials_process_shutdown_started", "credentials_process_shutdown_ok"])
        expect(logs.filter(row => row.code === code)).toHaveLength(1);
      expect(logs.find(row => row.code === "credentials_process_shutdown_started").count).toBe(1);
      expect(logs.some(row => row.code === "credentials_pool_startup_recovery_failed")).toBe(false);
    }
  } finally {
    // The detached group owns both observer and connector, including a
    // connector whose observer failed before reporting its exit.
    if (child) {
      try { process.kill(-child.pid, "SIGKILL"); }
      catch (error) { if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error; }
    }
    if (child) await child.exited;
    release(); releaseRecovery?.(); hold.mockRestore();
    await recoveryServer?.stop(true);
    await host.close(); await f.close();
  }
// This contains external fixture startup too; only the single OS smoke above
// asserts elapsed time. Drain/cancellation correctness uses manual steps.
}, 60000);
