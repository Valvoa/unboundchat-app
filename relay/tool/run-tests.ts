// SPDX-License-Identifier: MIT
/** Preserve Worker/Node coverage, with independently selectable fixture files. */
import { spawn, spawnSync } from "node:child_process";
import { constants, writeSync, type BigIntStats } from "node:fs";
import { lstat, mkdir, mkdtemp, open, rm, statfs, writeFile, type FileHandle } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import type { Reporter, TestModule, TestRunEndReason, TestSpecification } from "vitest/node";
import type { SerializedError } from "vitest";

const scratchPipes = new WeakMap<NodeJS.ProcessEnv, number>();

/** Keep admission alive if the runner dies before its original child joins. */
export function relayScratchStdio(environment: NodeJS.ProcessEnv): number[] {
  const pipe = scratchPipes.get(environment);
  return pipe === undefined ? [] : [pipe];
}

/** Redact before bounding: clipping must not expose a partial credential. */
function failureExcerpt(value: string, bytes: number): string {
  let safe = value.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "");
  const secrets = Object.entries(process.env)
    .filter(([key, value]) => value && /secret|token|password|passwd|credential|api_?key|private_?key|authorization|service_role|signing|seed|(?:^|_)key(?:$|_)/i.test(key))
    .flatMap(([, value]) => [value!, ...value!.split("\n")])
    .filter(Boolean).sort((a, b) => b.length - a.length);
  for (const secret of secrets) safe = safe.split(secret).join("<REDACTED>");
  safe = safe
    .replace(/-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)/g, "<REDACTED>")
    .replace(/\bBearer\s+[^\s"']+/gi, "Bearer <REDACTED>")
    .replace(/(\b(?:api[_-]?key|token|password|secret|authorization)\b["']?\s*[:=]\s*)(?:"[^"]*(?:"|$)|'[^']*(?:'|$)|[^\s"',}]+)/gi, "$1<REDACTED>");
  const encoded = Buffer.from(safe);
  if (encoded.length <= bytes) return safe;
  let cut = bytes - 12;
  while (cut > 0 && (encoded[cut]! & 0xc0) === 0x80) cut--;
  return encoded.subarray(0, cut).toString("utf8") + " [truncated]";
}

function failureError(error: SerializedError) {
  const testFrame = /\.(?:test|spec)\.[cm]?[jt]sx?:\d+/;
  const stack = (error.stack ?? "").split("\n")
    .filter((line) => /^\s*(?:at\s|❯\s)/.test(line) && testFrame.test(line));
  if (!stack.length) {
    for (const frame of error.stacks ?? []) {
      const location = `${frame.file}:${frame.line}:${frame.column}`;
      if (testFrame.test(location)) stack.push(`    at ${location}`);
    }
  }
  return {
    message: failureExcerpt(error.message, 2048),
    diff: failureExcerpt(typeof error.diff === "string" ? error.diff : "", 4096),
    stack: failureExcerpt(stack.join("\n"), 2048),
  };
}

/** A positional Vitest selector can silently match no files in a larger batch. */
export function assertRelayTestManifest(expected: string[], actual: string[]): void {
  const selected = new Set(actual);
  const wanted = new Set(expected);
  const missing = expected.filter((file) => !selected.has(file));
  const unexpected = actual.filter((file) => !wanted.has(file));
  const duplicate = actual.filter((file, index) => actual.indexOf(file) !== index);
  if (missing.length || unexpected.length || duplicate.length) {
    throw new Error(`relay_test_manifest_mismatch missing=${missing.join(",")} unexpected=${unexpected.join(",")} duplicate=${duplicate.join(",")}`);
  }
}

function cloudflareStartupFailure(errors: ReadonlyArray<SerializedError>): "timeout" | "start_rejected" | undefined {
  // Vitest 4.1.11 and @cloudflare/vitest-plugin 1.1.2 expose uncoded pool startup errors here.
  for (const { message } of errors) {
    if (typeof message !== "string") continue;
    if (message === "[vitest-pool]: Timeout starting cloudflare-pool runner.") return "timeout";
    if (message.startsWith("[vitest-pool]: Failed to start cloudflare-pool worker for test files ")) return "start_rejected";
  }
}

/** Verifies explicit selectors and optionally retains errors lost by native JSON. */
export default class RelayTestManifestReporter implements Reporter {
  private shutdownWatchdog?: NodeJS.Timeout;

  private armFailureWatchdog(): void {
    process.exitCode = 1;
    this.shutdownWatchdog ??= setTimeout(() => {
      try {
        writeSync(2, "relay_test_shutdown_forced exit_code=1\n");
      } finally {
        process.exit(1);
      }
    }, 2_000).unref();
  }

  private expected(): string[] {
    return JSON.parse(process.env.UNBOUND_RELAY_TEST_EXPECTED_FILES ?? "[]");
  }

  private files(modules: ReadonlyArray<{ moduleId: string }>): string[] {
    return modules.map((module) => relative(process.cwd(), module.moduleId).split(sep).join("/"));
  }

  onTestRunStart(specifications: ReadonlyArray<TestSpecification>): void {
    const expected = this.expected();
    if (!expected.length) return;
    try {
      if (specifications.some((specification) => specification.project.config.isolate !== true)) {
        throw new Error("relay_test_isolation_required");
      }
      assertRelayTestManifest(expected, this.files(specifications));
    } catch (error) {
      this.armFailureWatchdog();
      throw error;
    }
  }

  async onTestRunEnd(
    modules: ReadonlyArray<TestModule>,
    unhandledErrors: ReadonlyArray<SerializedError> = [],
    _reason?: TestRunEndReason,
  ): Promise<void> {
    const startup = cloudflareStartupFailure(unhandledErrors);
    if (startup) {
      this.armFailureWatchdog();
      process.stderr.write(`relay_test_pool_start_failed pool=cloudflare-pool reason=${startup}\n`);
    }

    const expected = this.expected();
    if (expected.length) {
      // Keep every failing filename together near the gate's captured tail,
      // even when verbose assertions push earlier failures out of that tail.
      const failed = this.files(modules.filter((module) => module.state() === "failed"));
      if (failed.length) process.stderr.write(`relay_test_files_failed ${failed.join(" ")}\n`);
      const actual = this.files(modules);
      try {
        assertRelayTestManifest(expected, actual);
      } catch (error) {
        this.armFailureWatchdog();
        if (!startup) {
          const message = error instanceof Error ? error.message : "relay_test_manifest_validation_failed";
          process.stderr.write(message + "\n");
        }
      }
    }
    const report = process.env.UNBOUND_RELAY_REPORT_JSON;
    if (!report) return;
    // Vitest 4.1.11's JSON uses stack || message and omits the diff. Read the
    // final results here so retries cannot leave a stale failed attempt.
    const testResults = modules.filter((module) => module.state() === "failed").map((module) => ({
      name: failureExcerpt(module.moduleId, 2048),
      status: "failed",
      message: module.errors().slice(0, 3).map((error) => {
        const kept = failureError(error);
        return [kept.message, kept.diff, kept.stack].filter(Boolean).join("\n");
      }).join("\n"),
      assertionResults: [...module.children.allTests("failed")].map((test) => ({
        status: "failed",
        fullName: failureExcerpt(test.fullName, 2048),
        errors: test.result().errors?.slice(0, 3).map(failureError),
      })),
    }));
    await mkdir(dirname(report), { recursive: true });
    await writeFile(`${report}.failures.json`, JSON.stringify({ testResults }), { mode: 0o600 });
  }
}

export class RelayTestTemporaryError extends Error {
  constructor(readonly code: string) {
    super(code);
  }
}

export function assertRelayNodeRuntime(environment: NodeJS.ProcessEnv, cwd: string): void {
  const probe = spawnSync("node", ["-p", "process.versions.bun ?? ''"], {
    cwd,
    env: environment,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"],
    timeout: 5000,
  });
  if (probe.status !== 0 || probe.stdout.trim() !== "") {
    throw new RelayTestTemporaryError("relay_test_node_runtime_refused");
  }
}

/** Only fixed vocabulary crosses this boundary; never log messages or names. */
export function relayTestRunnerFailure(error: unknown): string {
  const errorClass = error instanceof RelayTestTemporaryError ? "RelayTestTemporaryError"
    : error instanceof AggregateError ? "AggregateError"
    : error instanceof TypeError ? "TypeError"
    : error instanceof RangeError ? "RangeError"
    : error instanceof SyntaxError ? "SyntaxError"
    : error instanceof ReferenceError ? "ReferenceError"
    : error instanceof Error ? "Error" : "UnknownThrownValue";
  const code = error instanceof Error ? (error as NodeJS.ErrnoException).code : undefined;
  const systemCodes = new Set([
    "ENOENT", "EACCES", "EPERM", "ENOSPC", "EMFILE", "ENFILE", "EIO", "ENOTDIR",
    "EISDIR", "EINVAL", "EPIPE", "EBADF", "EEXIST", "ENOMEM", "EAGAIN", "ENOSYS",
    "ELOOP", "ENOTEMPTY", "EROFS", "ENODEV", "E2BIG", "ENOEXEC",
    "ERR_INVALID_ARG_TYPE", "ERR_INVALID_ARG_VALUE", "ERR_OUT_OF_RANGE",
  ]);
  const temporaryCode = typeof code === "string" && /^(?:relay_test_tmp_(?:base_refused|capacity_refused|identity_changed|result_missing|admission_failed|admission_timed_out|admission_cancelled|pipe_failed)|relay_test_fixture_manifest_refused|relay_test_node_runtime_refused|mailbox_sqlite_fixture_(?:unknown|plaintext_in_logs))$/.test(code);
  const safeCode = typeof code === "string" && (systemCodes.has(code) ||
    (error instanceof RelayTestTemporaryError && temporaryCode)) ? code : "unknown";
  return `test_runner_failed error_class=${errorClass} code=${safeCode}`;
}

/** Opt-in private RAM scratch for the real Worker storage commits in CI. */
export async function withRelayTestTemporaryStorage<T>(
  work: (environment: NodeJS.ProcessEnv) => Promise<T>,
  environment: NodeJS.ProcessEnv = process.env,
): Promise<T> {
  const base = environment.UNBOUND_RELAY_TEST_TMP_BASE;
  if (base === undefined) return work(environment);
  if (process.platform !== "linux" || !isAbsolute(base)) {
    throw new RelayTestTemporaryError("relay_test_tmp_base_refused");
  }
  const capacity = await statfs(base, { bigint: true });
  // Use the separate shared-memory inode pool rather than global /tmp. Keep
  // enough free space for the suite's native SQLite files and Vite caches.
  if (capacity.type !== 0x01021994n) {
    throw new RelayTestTemporaryError("relay_test_tmp_capacity_refused");
  }
  const reservation = await acquireRelayScratch(base);
  const failures: unknown[] = [];
  let result: { value: T } | undefined;
  try {
    result = { value: await withPrivateRelayStorage(async selected => {
      scratchPipes.set(selected, reservation.pipe);
      try { return await work(selected); }
      finally { scratchPipes.delete(selected); }
    }, environment, base) };
  } catch (error) { failures.push(error); }
  try { await reservation.release(); } catch (error) { failures.push(error); }
  if (failures.length === 1) throw failures[0];
  if (failures.length > 1) throw new AggregateError(failures, "relay_test_and_admission_cleanup_failed");
  if (!result) throw new RelayTestTemporaryError("relay_test_tmp_result_missing");
  return result.value;
}

/** Pipe lifetime joins admission to its owner; no PID-based stale leases. */
async function acquireRelayScratch(base: string): Promise<{ pipe: number; release: () => Promise<void> }> {
  // Bun cannot inherit a child_process writable stream as an extra stdio
  // entry. Open a FIFO ourselves so both Bun and Node inherit a numeric fd.
  // Unlink it after opening: only live descriptors own this pipe's lifetime.
  const root = await mkdtemp(join(base, "unboundchat-relay-pipe-"));
  let reader: FileHandle | undefined, writer: FileHandle | undefined;
  try {
    const fifo = join(root, "lease");
    const created = spawnSync("mkfifo", ["-m", "600", fifo], { stdio: "ignore", timeout: 5000 });
    if (created.error || created.status !== 0) {
      throw new RelayTestTemporaryError("relay_test_tmp_pipe_failed");
    }
    reader = await open(fifo, constants.O_RDONLY | constants.O_NONBLOCK);
    writer = await open(fifo, constants.O_WRONLY);
    await rm(root, { recursive: true });
  } catch (error) {
    await writer?.close();
    await reader?.close();
    await rm(root, { recursive: true, force: true });
    throw error;
  }
  const heldReader = reader, heldWriter = writer;
  try {
    const child = spawn("python3", [fileURLToPath(new URL("./ram-scratch.py", import.meta.url)), base], {
      stdio: [heldReader.fd, "pipe", "pipe"],
    });
    let ready = false, stdout = "", stderr = "";
    let settle!: (error?: Error) => void;
    const closed = new Promise<Error | undefined>((done) => { settle = done; });
    child.on("error", () => settle(new RelayTestTemporaryError("relay_test_tmp_admission_failed")));
    child.stderr!.on("data", (chunk: Buffer) => { stderr = (stderr + chunk.toString()).slice(-256); });
    child.on("close", (code) => {
      const known = /^relay_test_tmp_(?:capacity_refused|admission_timed_out|admission_cancelled)$/.exec(stderr.trim());
      settle(code === 0 ? undefined : new RelayTestTemporaryError(known?.[0] ?? "relay_test_tmp_admission_failed"));
    });
    await new Promise<void>((done, reject) => {
      child.stdout!.on("data", (chunk: Buffer) => {
        stdout = (stdout + chunk.toString()).slice(-256);
        if (stdout === "READY\n") { ready = true; done(); }
      });
      void closed.then(error => { if (!ready) reject(error ?? new RelayTestTemporaryError("relay_test_tmp_admission_failed")); });
    });
    return {
      pipe: heldWriter.fd,
      release: async () => {
        await heldWriter.close();
        const error = await closed;
        await heldReader.close();
        if (error) throw error;
      },
    };
  } catch (error) {
    await heldWriter.close();
    await heldReader.close();
    throw error;
  }
}

async function withPrivateRelayStorage<T>(
  work: (environment: NodeJS.ProcessEnv) => Promise<T>,
  environment: NodeJS.ProcessEnv,
  base: string,
): Promise<T> {
  const path = await mkdtemp(join(base, "unboundchat-relay-tests-"));
  let held: FileHandle | undefined;
  let original: BigIntStats | undefined;
  let result: { value: T } | undefined;
  const failures: unknown[] = [];
  try {
    original = await lstat(path, { bigint: true });
    held = await open(path, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
    const captured = await held.stat({ bigint: true });
    if (!captured.isDirectory() || captured.dev !== original.dev || captured.ino !== original.ino) {
      throw new RelayTestTemporaryError("relay_test_tmp_identity_changed");
    }
    result = { value: await work({ ...environment, TMPDIR: path, TMP: path, TEMP: path }) };
  } catch (error) {
    failures.push(error);
  }
  try {
    const current = await lstat(path, { bigint: true });
    if (!original || !current.isDirectory() || current.dev !== original.dev || current.ino !== original.ino) {
      throw new RelayTestTemporaryError("relay_test_tmp_identity_changed");
    }
    await rm(path, { recursive: true });
  } catch (error) {
    failures.push(error);
  }
  try {
    await held?.close();
  } catch (error) {
    failures.push(error);
  }
  if (failures.length === 1) throw failures[0];
  if (failures.length > 1) throw new AggregateError(failures, "relay_test_and_tmp_cleanup_failed");
  if (!result) throw new RelayTestTemporaryError("relay_test_tmp_result_missing");
  return result.value;
}
/** Files whose SQLite cases talk to the loopback self-host mailbox fixture. */
export const mailboxSqliteFixtureTests = ["test/e2e-mailbox-hardening.test.ts"];

export interface TestRun {
  config: string;
  files: string[];
  /** Workerd cannot load `bun:sqlite`; this run needs the fixture sidecar. */
  mailboxSqliteFixture?: true;
}

export function relayTestReporterArguments(
  files: string[],
  report?: string,
  githubActions = false,
): string[] {
  return [
    ...(files.length ? ["--isolate"] : []),
    "--reporter=default",
    ...(!files.length && report && githubActions ? ["--reporter=github-actions"] : []),
    "--reporter=./tool/run-tests.ts",
    ...(report ? ["--reporter=json", `--outputFile.json=${report}`] : []),
  ];
}

export const nodeTests = [
  "test/retention-source-coverage.test.ts",
  "test/stock-release-tag.test.ts",

  "test/hermes-operations-legacy-port.test.ts",
  "test/hermes-operations-ram-admission.test.ts",






  "test/run-tests-node-runtime.test.ts",
  "test/stock-server-ownership.test.ts",











];

export function selectTestRuns(args: string[]): TestRun[] {
  if (args[0] === "--") args = args.slice(1);
  if (
    args.some((arg) =>
      !/^test\/(?:[a-zA-Z0-9_-]+\/)*[a-zA-Z0-9_-]+\.test\.ts$/.test(arg)
    )
  ) throw new Error("invalid_test_selector");

  if (args.length === 0) {
    return [{ config: "vitest.config.ts", files: [], mailboxSqliteFixture: true }, {
      config: "vitest.operations.config.ts",
      files: [],
    }];
  }
  const worker = args.filter((f) => !nodeTests.includes(f)),
    node = args.filter((f) => nodeTests.includes(f));
  const fixture = worker.some((f) => mailboxSqliteFixtureTests.includes(f));
  return [
    ...(worker.length
      ? [{
        config: "vitest.config.ts",
        files: worker,
        ...(fixture ? { mailboxSqliteFixture: true as const } : {}),
      }]
      : []),
    ...(node.length
      ? [{ config: "vitest.operations.config.ts", files: node }]
      : []),
  ];
}
/** Only the compatibility case owns the legacy port, including whole runs. */
export function isolateLegacyPortRuns(runs: TestRun[]): TestRun[] {
  const legacy = "test/hermes-operations-legacy-port.test.ts";
  return runs.flatMap((run) => {
    if (run.config !== "vitest.operations.config.ts") return [run];
    const files = run.files.length ? run.files : nodeTests;
    const ordinary = files.filter(file => file !== legacy);
    return [
      ...(ordinary.length ? [{ ...run, files: ordinary }] : []),
      ...(files.includes(legacy) ? [{ ...run, files: [legacy] }] : []),
    ];
  });
}
const fixtureReadyTimeoutMs = 15_000;

/**
 * Owns the self-host SQLite sidecar for one Vitest run, then stops it. A start
 * that never reports ready is unknown, never a retry. Sidecar output must not
 * contain the privacy canaries the hardening suite seals.
 */
export async function withMailboxSqliteFixture<T>(
  root: string,
  environment: NodeJS.ProcessEnv,
  work: (environment: NodeJS.ProcessEnv) => Promise<T>,
): Promise<T> {
  const child = spawn("bun", [
    "--no-env-file",
    "test/fixtures/mailbox-hardening/sqlite.mjs",
  ], { cwd: root, env: environment, stdio: ["ignore", "pipe", "pipe", ...relayScratchStdio(environment)] });
  let output = "";
  const closed = new Promise<void>((done) => {
    child.on("close", () => done());
    child.on("error", () => done());
  });
  const ready = new Promise<string | undefined>((done) => {
    const timer = setTimeout(() => done(undefined), fixtureReadyTimeoutMs);
    let stdout = "";
    // Descriptors 1/2 are explicitly piped; extra inherited descriptors make
    // Node's generic spawn overload lose that non-null type information.
    child.stdout!.setEncoding("utf8");
    child.stderr!.setEncoding("utf8");
    child.stdout!.on("data", (chunk: string) => {
      output += chunk;
      stdout += chunk;
      // Wait for the whole stdout line: a pipe chunk may split the port digits.
      const match = /^MAILBOX_SQLITE_FIXTURE READY (http:\/\/127\.0\.0\.1:(\d{1,5}))\r?\n/m.exec(stdout);
      if (match && Number(match[2]) > 0 && Number(match[2]) <= 65535) {
        clearTimeout(timer);
        done(match[1]);
      }
    });
    child.stderr!.on("data", (chunk: string) => { output += chunk; });
    child.on("error", () => { clearTimeout(timer); done(undefined); });
    child.on("close", () => { clearTimeout(timer); done(undefined); });
  });
  try {
    const endpoint = await ready;
    if (!endpoint) {
      process.stderr.write(output.slice(-4000));
      throw new RelayTestTemporaryError("mailbox_sqlite_fixture_unknown");
    }
    return await work({ ...environment, UNBOUND_MAILBOX_SQLITE_ENDPOINT: endpoint });
  } finally {
    child.kill("SIGTERM");
    await closed;
    if (/cross-stack-private|private-file-canary/.test(output)) {
      throw new RelayTestTemporaryError("mailbox_sqlite_fixture_plaintext_in_logs");
    }
  }
}

async function main() {
  let runs;
  try {
    runs = isolateLegacyPortRuns(selectTestRuns(process.argv.slice(2)));
  } catch {
    process.stderr.write("invalid_test_selector\n");
    process.exitCode = 2;
    return;
  }
  const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
  if (runs.some(run => run.files.length === 0 || run.files.some(file =>
    /^test\/media-(?:lifecycle|protocol)(?:-[a-z]+)?\.test\.ts$/.test(file) ||
    file === "test/hermes-operations-legacy-port.test.ts" ||
    file === "test/hermes-operations.test.ts" ||
    /^test\/retention-invariants(?:-[a-z]+)?\.test\.ts$/.test(file)))) {
    try {
      const { checkGroups } = await import("./check-fixture-groups");
      checkGroups(root);
    } catch {
      throw new RelayTestTemporaryError("relay_test_fixture_manifest_refused");
    }
  }
  let termination: NodeJS.Signals | null = null;
  await withRelayTestTemporaryStorage(async (environment) => {
    assertRelayNodeRuntime(environment, root);
    const requestedReport = environment.UNBOUND_RELAY_REPORT_JSON;
    const report = requestedReport ? resolve(root, requestedReport) : undefined;
    if (report) {
      // Each coordinator owns a native Vitest report. Keep the first at the
      // requested path for existing timing readers; the gate also reads parts.
      await rm(report, { force: true });
      await rm(`${report}.failures.json`, { force: true });
      await rm(`${report}.parts`, { recursive: true, force: true });
      if (runs.length > 1) await mkdir(`${report}.parts`, { recursive: true });
    }
    for (const [index, run] of runs.entries()) {
      const reportPath = report && (index === 0 ? report : join(`${report}.parts`, `${index}.json`));
      const vitest = (runEnvironment = environment) => new Promise<
        { code: number | null; signal: NodeJS.Signals | null }
      >((done, reject) => {
        const arguments_ = [
          resolve(root, "node_modules/vitest/vitest.mjs"),
          "run",
          "--config",
          run.config,
          ...relayTestReporterArguments(run.files, reportPath, runEnvironment.GITHUB_ACTIONS === "true"),
          ...run.files,
        ];
        const fixedPort = process.platform === "linux" &&
          run.files.includes("test/hermes-operations-legacy-port.test.ts");
        const child = spawn(fixedPort ? "bash" : "node", fixedPort
          ? [resolve(root, "../tool/ci/with_resources.sh"),
            "--lock=legacy-operations-port:exclusive", "--", "node", ...arguments_]
          : arguments_, {
          cwd: root,
          stdio: ["inherit", "inherit", "inherit", ...relayScratchStdio(environment)],
          env: {
            ...runEnvironment,
            // Each Vitest coordinator must write beside its own native report.
            UNBOUND_RELAY_REPORT_JSON: reportPath,
            UNBOUND_RELAY_VITE_CACHE: resolve(runEnvironment.TMPDIR ?? root, `vite-cache-${process.pid}`),
            UNBOUND_RELAY_TEST_EXPECTED_FILES: JSON.stringify(run.files),
          },
        });
        let spawnError: Error | undefined;
        const forward = (signal: NodeJS.Signals) => {
          termination = signal;
          child.kill(signal);
        };
        const term = () => forward("SIGTERM"),
          interrupt = () => forward("SIGINT");
        process.on("SIGTERM", term);
        process.on("SIGINT", interrupt);
        child.on("error", (error) => { spawnError = error; });
        child.on("close", (code, signal) => {
          process.off("SIGTERM", term);
          process.off("SIGINT", interrupt);
          if (spawnError) reject(spawnError);
          else done({ code, signal });
        });
      });
      const result = run.mailboxSqliteFixture
        ? await withMailboxSqliteFixture(root, environment, vitest)
        : await vitest();
      if (termination || result.signal) {
        termination ??= result.signal;
        return;
      }
      if (result.code !== 0) {
        process.exitCode = result.code ?? 1;
        return;
      }
    }
  });
  // Re-raise cancellation only after the original child closes and its owned
  // temporary directory is retired. Never delete another invocation's root.
  if (termination !== null) process.kill(process.pid, termination);
}
if (
  process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)
) {
  void main().catch((error: unknown) => {
    process.stderr.write(relayTestRunnerFailure(error) + "\n");
    process.exitCode = 1;
  });
}
