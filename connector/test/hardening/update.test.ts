// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { readFileSync, existsSync, writeFileSync } from "node:fs";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runtimeFixture, type RuntimeSetupOperation } from "../cli/update-runtime-fixture";
import { Hermes } from "../core/helpers";
import { CliError } from "../../src/cli/args";
import { DeliveryStore } from "../../src/core/store";
import { E2EStore } from "../../src/e2e/store";
import { loadIdentity } from "../../src/e2e/pairing";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import { buildEnvelope, newHeader, openEnvelope } from "../../src/e2e/wire";

for (const boundary of ["log_before_commit", "log_during_commit", "log_after_commit", "enqueue_during_commit", "socket_before_send", "socket_after_send", "mailbox_during_commit", "mailbox_after_commit", "stored_after_reply"]) for (const startupFlushed of boundary === "socket_after_send" ? [false, true] : [false]) {
  test(`F_update_${boundary}${startupFlushed ? "_startup_flushed" : ""}: real N daemon is killed mid-delivery and signed N+1 opens its state`, async () => {
    const f = await runtimeFixture({ hosted: false, faultBoundary: boundary });
    try {
      const core = new DeliveryStore(f.configData.dataDir), key = readFileSync(join(f.configData.dataDir, "e2e-wrapping.key")), store = new E2EStore(core.db, key);
      const beforeList = store.list(f.binding), beforeIdentity = loadIdentity(store, f.binding);
      const root = core.binding(f.binding).root_id;
      store.destroy(); core.close(); key.fill(0);
      const requestId = crypto.randomUUID(), action = { op: "send", chat_id: root, content: "synthetic-update-turn", metadata: {} };
      const url = `http://127.0.0.1:${f.configData.listen!.port}`;
      const hermes = new Hermes(url, f.binding, f.credentials.secret); await hermes.next();
      // Wait for the actual transport to isolate this socket fault from the
      // transport-ready recovery of an earlier accepted event.
      if (boundary === "socket_after_send") {
        const deadline = performance.now() + 10000;
        while (!existsSync(join(f.root, "fault-boundary.startup-ready"))) {
          if (performance.now() >= deadline) throw Error("update_transport_missing");
          await Bun.sleep(10);
        }
        const db = new Database(join(f.configData.dataDir, "delivery.sqlite"), { readonly: true });
        try { expect(db.query("SELECT count(*) AS n FROM ops WHERE code='encrypted_runtime_ready'").get()).toEqual({ n: 0 }); }
        finally { db.close(); }
      }
      if (startupFlushed) {
        writeFileSync(join(f.root, "fault-boundary.startup-release"), "ready");
        const deadline = performance.now() + 10000;
        while (!existsSync(join(f.root, "fault-boundary.startup"))) {
          if (performance.now() >= deadline) throw Error("update_startup_missing");
          await Bun.sleep(10);
        }
        await f.waitReady();
      }
      writeFileSync(join(f.root, "fault-boundary.armed"), "ready");
      hermes.send({ type: "outbound", requestId, action });
      if (boundary === "socket_after_send" && !startupFlushed) {
        expect(await hermes.next()).toMatchObject({ type: "outbound_result", requestId, result: { success: true, message_id: requestId } });
        expect(existsSync(join(f.root, "fault-boundary.startup"))).toBe(false);
        writeFileSync(join(f.root, "fault-boundary.startup-release"), "ready");
      }
      const deadline = performance.now() + 10000;
      while (!existsSync(join(f.root, "fault-boundary"))) {
        if (performance.now() >= deadline) throw Error("update_boundary_missing");
        await Bun.sleep(10);
      }
      await f.stop("SIGKILL");
      const crashCore = new DeliveryStore(f.configData.dataDir), crashKey = readFileSync(join(f.configData.dataDir, "e2e-wrapping.key")), crashStore = new E2EStore(crashCore.db, crashKey);
      const savedBytes = crashStore.outgoing(f.binding, f.self.device.id);
      try {
        if (boundary === "socket_after_send") {
          const mailbox = new Database(join(f.configData.dataDir, "mailbox.sqlite"));
          try {
            const answers = savedBytes.filter(e => e.header.notify_class === "answer");
            expect(answers).toHaveLength(1);
            const event = answers[0]!;
            expect(openEnvelope(event, f.phone.device.id, f.phone.encryption, beforeList)).toMatchObject({ operation: "event", body: { messageId: requestId } });
            expect(crashCore.db.query("SELECT COUNT(*) AS n FROM events").get()).toEqual({ n: 1 });
            // Every predecessor was admitted, but this event's real WSS write
            // was interrupted before the embedded listener could admit it.
            // A profile refresh may enqueue a silent successor while the
            // stock connection changes during startup. Match this answer's
            // predecessors rather than assuming it is the last queued seal.
            expect(mailbox.query("SELECT id FROM mb_envelopes ORDER BY seq").all()).toEqual(savedBytes.filter(e => e.header.seq < event.header.seq).map(e => ({ id: e.header.id })));
          } finally { mailbox.close(); }
        }
      } finally { crashStore.destroy(); crashCore.close(); crashKey.fill(0); }
      // The updater requires a live old status. Starting N again would hit its
      // deliberate barrier; replace only its test instrumentation with the
      // identical, uninstrumented N bundle before the signed update protocol.
      const { binary } = await import("../cli/update-runtime-fixture");
      await Bun.write(f.target, await binary("0.2.19"));
      expect((await f.start()).code).toBe(0);
      await f.update();
      expect((await f.status()).version).toBe("0.2.20"); await f.preserved();
      const retry = new Hermes(url, f.binding, f.credentials.secret); await retry.next();
      expect(await retry.action(action, requestId)).toEqual({ success: true, message_id: requestId });
      retry.ws.close();
      await f.stop();
      const reopened = new DeliveryStore(f.configData.dataDir), retainedKey = readFileSync(join(f.configData.dataDir, "e2e-wrapping.key")), sealed = new E2EStore(reopened.db, retainedKey);
      try {
        expect(sealed.list(f.binding)).toEqual(beforeList);
        expect(loadIdentity(sealed, f.binding)).toEqual(beforeIdentity);
        expect(reopened.db.query("PRAGMA integrity_check").get()).toEqual({ integrity_check: "ok" });
        expect(reopened.db.query("SELECT COUNT(*) AS n FROM events").get()).toEqual({ n: 1 });
        expect(reopened.db.query("SELECT COUNT(*) AS n FROM receipts WHERE scope='stock'").get()).toEqual({ n: 1 });
        const outgoing = sealed.outgoing(f.binding, f.self.device.id);
        expect(outgoing.slice(0, savedBytes.length)).toEqual(savedBytes);
        expect(outgoing.map(e => e.header.seq)).toEqual(outgoing.map((_, i) => i + 1));
        expect(outgoing.map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, beforeList)).filter(p => p.operation === "event")).toHaveLength(1);
      } finally { sealed.destroy(); reopened.close(); retainedKey.fill(0); }
    } finally { await f.close(); }
  // This exercises crash recovery across builds and several real daemon starts,
  // not upgrade latency. Under ten busy loops the unchanged case reached 35.9 s
  // and Bun killed its daemon at the old 30 s case deadline.
  }, 120_000);
}

for (const boundary of ["receive_before_commit", "receive_during_commit", "receive_after_commit", "receive_after_ack"]) {
  test(`F_update_${boundary}: real N receive is killed and N+1 deduplicates the retained input`, async () => {
    const f = await runtimeFixture({ hosted: false, faultBoundary: boundary });
    try {
      const core = new DeliveryStore(f.configData.dataDir), key = readFileSync(join(f.configData.dataDir, "e2e-wrapping.key")), store = new E2EStore(core.db, key);
      const readyBy = performance.now() + 10000;
      while (!store.get(f.binding, "scope", f.phone.device.id)) {
        if (performance.now() >= readyBy) throw Error("update_scope_missing");
        await Bun.sleep(10);
      }
      const list = store.list(f.binding), scope = store.get<any>(f.binding, "scope", f.phone.device.id).scope;
      const payload = { kind: "app_v3", operation: "protocol", request_id: "ab".repeat(16), scope, body: { maxVersion: 3, accept: [] }, preview: null };
      const envelope = buildEnvelope(newHeader(list, f.phone.device.id, 1, payload), payload, list, f.phone.signing);
      store.destroy(); core.close(); key.fill(0);
      const client = await WssMailboxClient.connect(`wss://127.0.0.1:${f.configData.e2e!.port}/e2e/v1`, f.binding, f.phone, undefined, readFileSync(f.configData.e2e!.tlsCert!, "utf8"));
      writeFileSync(join(f.root, "fault-boundary.armed"), "ready");
      await client.send({ type: "publish", envelope });
      const deadline = performance.now() + 10000;
      while (!existsSync(join(f.root, "fault-boundary"))) { if (performance.now() >= deadline) throw Error("update_receive_boundary_missing"); await Bun.sleep(10); }
      await f.stop("SIGKILL"); await client.close();
      const crashCore = new DeliveryStore(f.configData.dataDir), crashKey = readFileSync(join(f.configData.dataDir, "e2e-wrapping.key")), crashStore = new E2EStore(crashCore.db, crashKey);
      try {
        const committed = ["receive_after_commit", "receive_after_ack"].includes(boundary);
        expect(crashStore.through(f.binding, 1, f.phone.device.id)).toBe(committed ? 1 : 0);
        const acks = crashStore.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, list)).filter(p => p.kind === "delivery_ack");
        expect(acks).toHaveLength(boundary === "receive_after_ack" ? 1 : 0);
      } finally { crashStore.destroy(); crashCore.close(); crashKey.fill(0); }
      const { binary } = await import("../cli/update-runtime-fixture");
      await Bun.write(f.target, await binary("0.2.19"));
      expect((await f.start()).code).toBe(0); await f.update(); await f.preserved();
      await f.stop();
      const reopened = new DeliveryStore(f.configData.dataDir), savedKey = readFileSync(join(f.configData.dataDir, "e2e-wrapping.key")), sealed = new E2EStore(reopened.db, savedKey);
      try {
        expect(sealed.list(f.binding)).toEqual(list);
        expect(sealed.receive(envelope, f.self).duplicate).toBe(true);
        expect(sealed.entries<any>(f.binding, "inbox")).toHaveLength(1);
        expect(sealed.entries<any>(f.binding, "inbox")[0]!.value.state).toBe("complete");
        expect(sealed.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, list)).filter(p => p.request_id === payload.request_id)).toHaveLength(1);
        expect(reopened.db.query("PRAGMA integrity_check").get()).toEqual({ integrity_check: "ok" });
      } finally { sealed.destroy(); reopened.close(); savedKey.fill(0); }
    } finally { await f.close(); }
  // This exercises crash recovery across builds and several real daemon starts,
  // not upgrade latency. Under ten busy loops the unchanged case reached 35.9 s
  // and Bun killed its daemon at the old 30 s case deadline.
  }, 120_000);
}

type RuntimeFixture = Awaited<ReturnType<typeof runtimeFixture>>;
type UpdateAttempt = (afterOut?: (line: string) => void) => Promise<string[]>;
type UpdateAttemptReport = {
  stages: string[];
  elapsedMs: number;
  rejected: boolean;
  errorCode?: string;
  exitCode?: number;
  restartRejections: string[];
};

const updateSteps = [
  "setup",
  "interrupted_update_resolves",
  "finalization_pending",
  "pending_journal",
  "interrupted_update_rejects",
  "interrupted_operation_incomplete",
  "second_update",
  "rollback_interruption",
  "retained_journal",
  "retained_backup",
  "retained_staged_floor",
  "replaced_binary",
  "read_staged_floor",
  "resume_ok",
  "finalization_ok",
  "committed_floor",
  "journal_removed",
  "backup_removed",
  "staged_floor_removed",
  "identity_preserved",
  "status_version",
  "close",
] as const;
type UpdateStep = (typeof updateSteps)[number];

const restartKinds = ["Error", "TypeError", "RangeError", "SyntaxError", "TimeoutError"];
const restartErrnos = [
  "ENOENT", "EACCES", "EEXIST", "ENOTDIR", "EISDIR", "ENOSPC",
  "EIO", "EADDRINUSE", "ECONNREFUSED", "EPIPE", "ETIMEDOUT",
];

function classifyRestartRejection(error: unknown): string {
  const kind = error instanceof CliError ? "CliError" :
    error instanceof Error ? restartKinds.find(kind => kind === error.name) ?? "other" : "other";
  const code = typeof error === "object" && error !== null && "code" in error ? error.code : undefined;
  const errno = restartErrnos.find(errno => errno === code) ?? "other";
  return `${kind}/${errno}`;
}

// Fixture failure codes. Text after a code may hold paths, bundler logs or
// daemon stderr, so only the code and the daemon's numeric exit are reported.
const setupErrorCodes = [
  "test_daemon_start_failed", "test_daemon_start_output_limit",
  "test_daemon_exited_before_recovery_ready", "test_daemon_recovery_readiness_timed_out",
  "test_port_unavailable", "test_bundle_failed", "test_fault_target_not_unique", "test_fixture_closing",
];

function describeSetupFailure(operation: RuntimeSetupOperation | "returned" | undefined, error: unknown): string {
  const message = error instanceof Error ? error.message : "";
  const code = setupErrorCodes.find(code => message === code || message.startsWith(code + ":"));
  const exit = code === "test_daemon_start_failed" ? /^test_daemon_start_failed: exit=(\d{1,3}):/.exec(message)?.[1] : undefined;
  // Bun colours matcher messages with SGR escapes on a TTY or FORCE_COLOR.
  const assertion = error instanceof Error && message.replace(/\x1b\[[0-9;]*m/g, "").startsWith("expect(");
  // Bun.build rejects a failed bundle with an AggregateError whose nested
  // build messages hold paths, so only this fixed category is reported.
  const bundle = operation === "build_binaries" && error instanceof AggregateError;
  const category = code ?? (assertion ? "assertion" : bundle ? "bundle_rejected" : classifyRestartRejection(error));
  return `setup operation=${operation ?? "none"}, error=${category}, exit status=${exit ?? "none"}`;
}

function recoveryFiles(target: string) {
  return {
    journal: target + ".update-pending.json",
    backup: target + ".update-previous",
    stagedFloor: target + ".release-latest.pending",
  };
}

async function withUpdateReport(
  check: (f: RuntimeFixture, update: UpdateAttempt, step: (id: UpdateStep) => void) => Promise<void>,
  open: (setupStep: (operation: RuntimeSetupOperation) => void) => Promise<RuntimeFixture> =
    setupStep => runtimeFixture({ hosted: false, setupStep }),
) {
  const attempts: UpdateAttemptReport[] = [];
  let retained: string | undefined;
  let setupOperation: RuntimeSetupOperation | "returned" | undefined;
  let setupFailure: string | undefined;
  let currentStep: UpdateStep = "setup";
  let failedAt: UpdateStep | undefined;
  let closeAlsoFailed = false;
  let f: RuntimeFixture | undefined;
  const step = (id: UpdateStep) => { currentStep = id; };
  const yesNo = (exists: boolean) => exists ? "yes" : "no";
  const update = (f: RuntimeFixture): UpdateAttempt => async afterOut => {
    const stages: string[] = [], restartRejections: string[] = [];
    const attempt: UpdateAttemptReport = { stages, restartRejections, elapsedMs: 0, rejected: false };
    attempts.push(attempt);
    const started = performance.now();
    try {
      await f.update({
        out(line: string) {
          f.lines.push(line);
          const code = /^\{"code":"(connector_update_[a-z0-9_]+)"/.exec(line)?.[1];
          if (code) stages.push(code);
          afterOut?.(line);
        },
        run: async (...args: Parameters<RuntimeFixture["run"]>) => {
          const [argv] = args;
          if (argv[0] !== "systemctl" || !argv.includes("restart")) return f.run(...args);
          try { return await f.run(...args); }
          catch (error) {
            restartRejections.push(classifyRestartRejection(error));
            throw error;
          }
        },
      });
      return stages;
    } catch (error) {
      attempt.rejected = true;
      if (error instanceof CliError) {
        const code = error.errorCode;
        if (code && /^[a-z][a-z0-9_]{0,79}$/.test(code)) attempt.errorCode = code;
        attempt.exitCode = error.exitCode;
      }
      throw error;
    } finally {
      attempt.elapsedMs = Math.round(performance.now() - started);
      if (attempts.length === 1) {
        const { journal, backup, stagedFloor } = recoveryFiles(f.target);
        retained = `journal survived ${yesNo(existsSync(journal))}, backup survived ${yesNo(existsSync(backup))}, staged floor survived ${yesNo(existsSync(stagedFloor))}`;
      }
    }
  };
  try {
    f = await open(operation => { setupOperation = operation; });
    setupOperation = "returned";
    await check(f, update(f), step);
  } catch (error) {
    failedAt = currentStep;
    if (failedAt === "setup") setupFailure = describeSetupFailure(setupOperation, error);
  } finally {
    if (f) {
      try {
        await f.close();
      } catch {
        if (failedAt) closeAlsoFailed = true;
        else failedAt = "close";
      }
    }
  }
  if (!failedAt) return;

  const summaries = attempts.map((attempt, index) =>
    `attempt ${index + 1}: ${attempt.rejected ? "rejected" : "resolved"}, elapsed ${attempt.elapsedMs} ms, ` +
    `CliError errorCode=${attempt.errorCode ?? "none"} exitCode=${attempt.exitCode ?? "none"}, ` +
    `restart rejections=${attempt.restartRejections.join(", ") || "none"}, stages=${attempt.stages.join(" -> ") || "none"}`);
  const report = Error([
    `Update hardening check failed at step=${failedAt}`,
    setupFailure,
    ...summaries,
    retained,
    attempts.length === 1 ? "attempt two not run" : undefined,
    closeAlsoFailed ? "close also failed" : undefined,
  ].filter(Boolean).join("\n"));
  delete report.stack;
  throw report;
}

for (const stage of ["prepare_ok", "replace_ok", "commit_started"]) {
  test(`F_update_write_${stage}: interrupted upgrade finalization preserves identity and resumes`, async () => {
    await withUpdateReport(async (f, update, step) => {
      const interrupted = update(line => {
        if (line.includes(`"connector_update_${stage}"`)) throw Error("injected_upgrade_write_fault");
      });
      if (stage === "commit_started") {
        step("interrupted_update_resolves");
        await interrupted;
        step("finalization_pending");
        expect(f.lines.join()).toContain("update_finalization_pending");
        step("pending_journal");
        expect(existsSync(f.target + ".update-pending.json")).toBe(true);
      } else {
        step("interrupted_update_rejects");
        await expect(interrupted).rejects.toThrow();
        step("interrupted_operation_incomplete");
        expect(f.lines.join()).not.toContain("connector_update_operation_ok");
      }
      step("second_update");
      await update();
      step("identity_preserved");
      await f.preserved();
      step("status_version");
      expect((await f.status()).version).toBe("0.2.20");
    });
  // This bound is not the property under test because signed upgrade finalization and identity preservation are checked after actual daemon readiness, not against elapsed time.
  }, 120_000);
}

test("retained update journal resumes the replaced binary and preserves identity", async () => {
  await withUpdateReport(async (f, update, step) => {
    const { journal, backup, stagedFloor } = recoveryFiles(f.target);
    const floor = f.target + ".release-latest.json";
    const rollbackInterruption = Error("injected_before_upgrade_rollback");
    const interrupted = update(line => {
      if (line.includes('"connector_update_replace_ok"')) throw Error("injected_upgrade_write_fault");
      if (line.includes('"connector_update_rollback_started"')) throw rollbackInterruption;
    });
    step("rollback_interruption");
    await expect(interrupted).rejects.toBe(rollbackInterruption);
    step("retained_journal");
    expect(existsSync(journal), "retained journal after attempt one").toBe(true);
    step("retained_backup");
    expect(existsSync(backup)).toBe(true);
    step("retained_staged_floor");
    expect(existsSync(stagedFloor)).toBe(true);
    step("replaced_binary");
    expect(readFileSync(f.target).equals(f.newBinary)).toBe(true);
    step("read_staged_floor");
    const preparedFloor = readFileSync(stagedFloor, "utf8");

    step("second_update");
    const resumed = await update();
    step("resume_ok");
    expect(resumed).toContain("connector_update_resume_ok");
    step("finalization_ok");
    expect(resumed).toContain("connector_update_finalization_ok");
    step("committed_floor");
    expect(readFileSync(floor, "utf8") === preparedFloor).toBe(true);
    step("journal_removed");
    expect(existsSync(journal)).toBe(false);
    step("backup_removed");
    expect(existsSync(backup)).toBe(false);
    step("staged_floor_removed");
    expect(existsSync(stagedFloor)).toBe(false);
    step("identity_preserved");
    await f.preserved();
    step("status_version");
    expect((await f.status()).version).toBe("0.2.20");
  });
// This bound is not the property under test because signed upgrade finalization and identity preservation are checked after actual daemon readiness, not against elapsed time.
}, 120_000);

const reportSentinel = "SENTINEL_raw /tmp/connector-runtime-update-SENTINEL https://sentinel.invalid/?token=SENTINEL";

async function setupReport(open: Parameters<typeof withUpdateReport>[1]) {
  const report: unknown = await withUpdateReport(async () => {}, open).then(() => undefined, error => error);
  expect(report).toBeInstanceOf(Error);
  const { message, stack } = report as Error;
  expect(message).not.toContain("SENTINEL");
  expect(stack).toBeUndefined();
  return message.split("\n");
}

test("update report names the failed fixture setup operation and a safe category", async () => {
  let assertion: unknown;
  try { expect(reportSentinel).toBe("expected"); } catch (error) { assertion = error; }
  const cases: [RuntimeSetupOperation, unknown, string][] = [
    ["start_daemon", Error(`test_daemon_start_failed: exit=7: ${reportSentinel}`), "error=test_daemon_start_failed, exit status=7"],
    ["start_daemon", Error("test_daemon_recovery_readiness_timed_out"), "error=test_daemon_recovery_readiness_timed_out, exit status=none"],
    ["build_binaries", Error(`test_bundle_failed: ${reportSentinel}`), "error=test_bundle_failed, exit status=none"],
    ["free_ports", Object.assign(Error(reportSentinel), { code: "EADDRINUSE" }), "error=Error/EADDRINUSE, exit status=none"],
    ["tls_certificate", assertion, "error=assertion, exit status=none"],
    ["tls_certificate", Error(`\x1b[2mexpect(\x1b[0m\x1b[31mreceived\x1b[0m: ${reportSentinel}`), "error=assertion, exit status=none"],
    ["pair_identity", Object.assign(Error(reportSentinel), { name: reportSentinel, code: reportSentinel }), "error=other/other, exit status=none"],
    ["write_config", reportSentinel, "error=other/other, exit status=none"],
  ];
  for (const [operation, error, category] of cases) {
    expect(await setupReport(async setupStep => { setupStep("temp_root"); setupStep(operation); throw error; })).toEqual([
      "Update hardening check failed at step=setup",
      `setup operation=${operation}, ${category}`,
    ]);
  }
  expect(await setupReport(async () => { throw Error(reportSentinel); })).toEqual([
    "Update hardening check failed at step=setup",
    "setup operation=none, error=Error/other, exit status=none",
  ]);
});

test("update report gives a real rejected Bun.build a fixed bundle category", async () => {
  const dir = await mkdtemp(join(tmpdir(), "connector-update-report-SENTINEL-"));
  let rejection: unknown;
  try {
    rejection = await Bun.build({ entrypoints: [join(dir, "missing-SENTINEL.ts")], target: "bun" }).then(() => undefined, error => error);
  } finally { await rm(dir, { recursive: true, force: true }); }
  expect(rejection).toBeInstanceOf(AggregateError);
  expect(await setupReport(async setupStep => { setupStep("temp_root"); setupStep("build_binaries"); throw rejection; })).toEqual([
    "Update hardening check failed at step=setup",
    "setup operation=build_binaries, error=bundle_rejected, exit status=none",
  ]);
});

test("update report still closes a returned fixture whose check fails before its first step", async () => {
  let closed = 0;
  const fixture = { async close() { closed++; } } as unknown as RuntimeFixture;
  const report: unknown = await withUpdateReport(async () => { throw Error(reportSentinel); }, async () => fixture).then(() => undefined, error => error);
  expect(closed).toBe(1);
  expect((report as Error).message.split("\n")).toEqual([
    "Update hardening check failed at step=setup",
    "setup operation=returned, error=Error/other, exit status=none",
  ]);
});
