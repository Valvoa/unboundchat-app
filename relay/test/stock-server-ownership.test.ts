// SPDX-License-Identifier: MIT
import { mkdtempSync, rmSync } from 'node:fs';
import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { mkdir, mkdtemp, readFile, readdir, rename, rm, stat, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it, vi } from "vitest";
import { RelayTestTemporaryError, selectTestRuns, withRelayTestTemporaryStorage } from "../tool/run-tests";

describe("relay test temporary storage", () => {
  it("preserves the caller's environment without an explicit RAM-storage opt-in", async () => {
    const environment = { TMPDIR: "/caller-owned", TEMP: "/another-caller-owned" };
    const primary = new Error("primary-test-failure");
    await expect(withRelayTestTemporaryStorage(async (received) => {
      expect(received).toBe(environment);
      throw primary;
    }, environment)).rejects.toBe(primary);
    expect(environment).toEqual({ TMPDIR: "/caller-owned", TEMP: "/another-caller-owned" });
  });

  it("refuses a relative opt-in before starting work", async () => {
    let started = false;
    await expect(withRelayTestTemporaryStorage(async () => { started = true; }, {
      UNBOUND_RELAY_TEST_TMP_BASE: "relative",
    })).rejects.toMatchObject({ code: "relay_test_tmp_base_refused" });
    expect(started).toBe(false);
  });

  // The canonical Linux gate opts in to its provisioned /dev/shm capacity.
  // Portable runs retain their normal temporary filesystem and exercise the
  // opt-out contract above rather than depending on a host's RAM allocation.
  describe.runIf(process.env.UNBOUND_RELAY_TEST_TMP_BASE !== undefined)("with provisioned RAM storage", () => {
    const base = process.env.UNBOUND_RELAY_TEST_TMP_BASE!;

    it.each([false, true])("retires only its private root after joined work (failure=%s)", async (fails) => {
      const sibling = await mkdtemp(join(base, "relay-test-sibling-"));
      const primary = new Error("primary-test-failure");
      let owned = "";
      let joined = false;
      const before = { ...process.env };
      try {
        await writeFile(join(sibling, "marker"), "untouched");
        const pending = withRelayTestTemporaryStorage(async (environment) => {
          owned = environment.TMPDIR!;
          expect(environment.TMP).toBe(owned);
          expect(environment.TEMP).toBe(owned);
          expect(owned).not.toBe(sibling);
          expect((await stat(owned)).mode & 0o777).toBe(0o700);
          await writeFile(join(owned, "commit"), "real-joined-write");
          expect(await readFile(join(owned, "commit"), "utf8")).toBe("real-joined-write");
          joined = true;
          if (fails) throw primary;
          return 73;
        });
        if (fails) await expect(pending).rejects.toBe(primary);
        else expect(await pending).toBe(73);
        expect(joined).toBe(true);
        await expect(stat(owned)).rejects.toMatchObject({ code: "ENOENT" });
        expect(await readFile(join(sibling, "marker"), "utf8")).toBe("untouched");
        expect(process.env).toEqual(before);
      } finally {
        await rm(sibling, { recursive: true });
      }
    });

    it("retains a replaced root and the primary failure instead of deleting foreign files", async () => {
      const parent = await mkdtemp(join(base, "relay-test-rebinding-"));
      const displaced = join(parent, "original");
      const primary = new Error("primary-test-failure");
      let owned = "";
      try {
        const pending = withRelayTestTemporaryStorage(async (environment) => {
          owned = environment.TMPDIR!;
          await writeFile(join(owned, "original-marker"), "owned");
          await rename(owned, displaced);
          await mkdir(owned, { mode: 0o700 });
          await writeFile(join(owned, "foreign-marker"), "foreign-untouched");
          throw primary;
        });
        await expect(pending).rejects.toMatchObject({
          errors: [primary, expect.any(RelayTestTemporaryError)],
        });
        expect(await readFile(join(displaced, "original-marker"), "utf8")).toBe("owned");
        expect(await readFile(join(owned, "foreign-marker"), "utf8")).toBe("foreign-untouched");
      } finally {
        // This fixture created both roots; the production helper refused them.
        if (owned) await rm(owned, { recursive: true });
        await rm(parent, { recursive: true });
      }
    });

    it("joins the original CLI child before retiring scratch and re-raising cancellation", async () => {
      const parent = await mkdtemp(join(base, "relay-test-cli-"));
      let child: ReturnType<typeof spawn> | undefined;
      try {
        await mkdir(join(parent, "tool"));
        await mkdir(join(parent, "node_modules/vitest"), { recursive: true });
        await writeFile(join(parent, "tool/run-tests.ts"), await readFile(new URL("../tool/run-tests.ts", import.meta.url)));
        await writeFile(join(parent, "tool/ram-scratch.py"), await readFile(new URL("../tool/ram-scratch.py", import.meta.url)));
        await writeFile(join(parent, "node_modules/vitest/vitest.mjs"), `
import { existsSync, writeFileSync } from 'node:fs';
process.on('SIGTERM', () => setTimeout(() => {
  writeFileSync(process.env.RELAY_JOIN_RECORD, JSON.stringify({ joined: true, scratchPresent: existsSync(process.env.TMPDIR) }));
  process.exit(0);
}, 30));
console.log(JSON.stringify({ pid: process.pid, scratch: process.env.TMPDIR }));
setInterval(() => {}, 1000);
`);
        const record = join(parent, "joined.json");
        child = spawn("bun", [join(parent, "tool/run-tests.ts"), "test/notification-preview.test.ts"], {
          env: { ...process.env, RELAY_JOIN_RECORD: record }, stdio: ["ignore", "pipe", "pipe"],
        });
        const closed = once(child, "close");
        const [ready] = await once(child.stdout!, "data");
        const original = JSON.parse(ready.toString()) as { pid: number; scratch: string };
        expect(child.kill("SIGTERM")).toBe(true);
        const [code, signal] = await closed;
        expect(code).toBeNull();
        expect(signal).toBe("SIGTERM");
        expect(JSON.parse(await readFile(record, "utf8"))).toEqual({ joined: true, scratchPresent: true });
        await expect(stat(original.scratch)).rejects.toMatchObject({ code: "ENOENT" });
        expect(() => process.kill(original.pid, 0)).toThrow();
      } finally {
        if (child && child.exitCode === null && child.signalCode === null) {
          const closed = once(child, "close");
          child.kill("SIGTERM");
          await closed;
        }
        await rm(parent, { recursive: true });
      }
    });
  });
});

const script = fileURLToPath(new URL("./run-stock-hermes.sh", import.meta.url));
const stockPython = fileURLToPath(new URL("./stock-hermes-v2026.8.31.py", import.meta.url));
const identity = "a".repeat(64);
const health = JSON.stringify({ ready: true, instanceId: identity });
const setup = `
set -euo pipefail
source "$STOCK_SCRIPT"
stock_tmp_root="$TEST_TMP"
relay_pid=""
run_root=""
trap stock_cleanup EXIT
stock_init_run
stock_instance_id="$TEST_ID"
printf '%s\\n' "$stock_instance_id" > "$run_root/.stock-instance"
base_url=http://127.0.0.1:1
printf 'owned-run-log\\n' > "$relay_log"
`;

async function shell(code: string, response = health, status = "200", contentType = "application/json", extraEnv: Record<string, string> = {}) {
  const dir = await mkdtemp(join(tmpdir(), "stock-ownership-test."));
  try {
    const inheritedEnv = { ...process.env };
    // Gate cache paths make stock_main re-exec through the real host locks,
    // losing these shell stubs and waiting behind unrelated stock preparation.
    // Keep every fixture in its private cache; explicit case overrides follow.
    for (const name of Object.keys(inheritedEnv)) {
      if (name.startsWith("HERMES_STOCK_") || name.startsWith("UNBOUND_STOCK_")) {
        delete inheritedEnv[name];
      }
    }
    return spawnSync("bash", ["-c", setup + code], {
      env: {
        ...inheritedEnv, STOCK_SCRIPT: script, TEST_TMP: dir, TEST_ID: identity,
        TEST_RESPONSE: response, TEST_STATUS: status, TEST_CONTENT_TYPE: contentType,
        HERMES_STOCK_CACHE_ROOT: join(dir, "cache"),
        HERMES_STOCK_NATIVE_CACHE_ROOT: join(dir, "native-cache"),
        HERMES_STOCK_LATEST_CACHE_ROOT: join(dir, "latest-cache"),
        ...extraEnv,
      },
      encoding: "utf8", timeout: 5000,
    });
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

const fakeCurl = `
curl() {
  printf '%s\\n' "$*" > "$run_root/request"
  printf '%s\\n%s\\n%s' "$TEST_RESPONSE" "$TEST_STATUS" "$TEST_CONTENT_TYPE"
}
`;

// Exercise the fixture's actual main/context with standard-library callbacks;
// this portable probe never imports the stock SDK or starts a live relay.
const homeProbe = `
import asyncio, json, os, pathlib, runpy, stat, sys
parent = pathlib.Path(sys.argv[2])
outcome, inherited = sys.argv[3:5]
sentinel = parent / "inherited-home"
sentinel.mkdir(exist_ok=True)
(sentinel / "untouched").write_text("sentinel")
if inherited == "inherited": os.environ["HERMES_HOME"] = str(sentinel)
else: os.environ.pop("HERMES_HOME", None)
original = os.environ.get("HERMES_HOME")
original_home = os.environ.get("HOME")
loaded = runpy.run_path(sys.argv[1], run_name="stock_home_unit")
main = loaded["main"]
observations = []
async def selected(_base, _source, _cohort):
    home = pathlib.Path(os.environ["HERMES_HOME"])
    assert home.parent == parent and home != sentinel
    assert stat.S_IMODE(home.stat().st_mode) == 0o700
    await asyncio.to_thread((home / "owned-marker").write_text, "owned")
    observations.append(home)
    if outcome == "hold":
        print(json.dumps({"home": str(home), "mode": stat.S_IMODE(home.stat().st_mode)}), flush=True)
        await asyncio.to_thread(sys.stdin.readline)
    if outcome == "error": raise ValueError("owned_home_primary")
main.__globals__["run"] = selected
sys.argv[:] = ["stock_home_unit", "--hermes-source", str(parent)]
try:
    main()
    assert outcome != "error"
except ValueError as error:
    assert outcome == "error" and str(error) == "owned_home_primary"
assert not observations[-1].exists()
assert os.environ.get("HERMES_HOME") == original
assert ("HERMES_HOME" in os.environ) == (original is not None)
assert os.environ.get("HOME") == original_home
assert len(set(observations)) == 1
assert (sentinel / "untouched").read_text() == "sentinel"
assert not any(name == "gateway" or name.startswith("gateway.") or name == "hermes_constants" for name in sys.modules)
if outcome != "hold": print("owned_main_contexts_joined")
`;

describe("stock server ownership", () => {
  it("isolates fixture cache and mode settings from the gate environment", async () => {
    const runnerCache = join(tmpdir(), "foreign-runner-cache");
    vi.stubEnv("RUNNER_TOOL_CACHE", runnerCache);
    for (const name of ["CACHE_ROOT", "NATIVE_CACHE_ROOT", "LATEST_CACHE_ROOT"]) {
      vi.stubEnv(`HERMES_STOCK_${name}`, join(runnerCache, "unboundchat", name));
    }
    vi.stubEnv("HERMES_STOCK_LOCAL_ONLY", "1");
    vi.stubEnv("HERMES_STOCK_LOCAL_CHECKOUT", join(runnerCache, "foreign-source"));
    vi.stubEnv("UNBOUND_STOCK_CACHE_READ_ONLY", "1");
    vi.stubEnv("UNBOUND_STOCK_CACHE_LOCKED", "hermes-pinned");
    try {
      const result = await shell(`
[[ "$HERMES_STOCK_CACHE_ROOT" == "$TEST_TMP/cache" ]]
[[ "$HERMES_STOCK_NATIVE_CACHE_ROOT" == "$TEST_TMP/native-cache" ]]
[[ "$HERMES_STOCK_LATEST_CACHE_ROOT" == "$TEST_TMP/latest-cache" ]]
[[ -z "\${HERMES_STOCK_LOCAL_ONLY+x}" && -z "\${HERMES_STOCK_LOCAL_CHECKOUT+x}" ]]
[[ -z "\${UNBOUND_STOCK_CACHE_READ_ONLY+x}" && -z "\${UNBOUND_STOCK_CACHE_LOCKED+x}" ]]
`);
      expect(result.status, result.stderr).toBe(0);
    } finally {
      vi.unstubAllEnvs();
    }
  });

  it("keeps explicitly persistent private evidence after original temporary cleanup", async () => {
    const parent = await mkdtemp(join(tmpdir(), "stock-failure-persistent."));
    const destination = join(parent, "failures");
    try {
      const result = await shell(`
original_root="$run_root"
stock_retain_failure 73
printf 'unrelated-untouched' > "$HERMES_STOCK_FAILURE_ROOT/untouched"
if stock_cleanup 73; then exit 31; else [[ "$?" == 73 ]]; fi
[[ ! -e "$original_root" ]]
run_root=""
`, health, "200", "application/json", { HERMES_STOCK_FAILURE_ROOT: destination });
      expect(result.status, result.stderr).toBe(0);
      expect(result.stdout).toBe("");
      const records = result.stderr.trim().split("\n").map((line) => JSON.parse(line));
      expect(records).toHaveLength(2);
      for (const record of records) expect(record).toEqual({
        qualification: "stock_failure_log_retention", retained: true,
        artifactBasename: expect.stringMatching(/^unboundchat-hermes-stock-failure\.[A-Za-z0-9_-]+$/),
      });
      expect((await stat(destination)).mode & 0o777).toBe(0o700);
      expect(await readFile(join(destination, "untouched"), "utf8")).toBe("unrelated-untouched");
      expect((await readdir(destination)).sort()).toEqual([...records.map((record) => record.artifactBasename), "untouched"].sort());
      for (const record of records) {
        const artifact = join(destination, record.artifactBasename);
        expect((await stat(artifact)).mode & 0o777).toBe(0o700);
        expect((await stat(join(artifact, "relay-tail.log"))).mode & 0o777).toBe(0o600);
        expect((await stat(join(artifact, "metadata.json"))).mode & 0o777).toBe(0o600);
        expect(await readFile(join(artifact, "relay-tail.log"), "utf8")).toBe("owned-run-log\n");
        expect(JSON.parse(await readFile(join(artifact, "metadata.json"), "utf8"))).toEqual({
          qualification: "stock_failure_log", originalExitCode: 73,
          originalBytes: 14, retainedBytes: 14, truncated: false,
          ownedInstanceVerified: true, relayWaitAttempted: false,
          relayWaitStatus: null, nativeOwnerRetirementClaim: false,
        });
      }
      // shell() already removed its entire original TEMP ancestor; evidence survives.
    } finally {
      await rm(parent, { recursive: true, force: true });
    }
  });

  it.each(["symlink", "wrong-mode"])("refuses an explicit %s failure destination without changing foreign state", async (kind) => {
    const result = await shell(`
original_root="$run_root"
mkdir -m 700 "$TEST_TMP/foreign"
printf 'unrelated-untouched' > "$TEST_TMP/foreign/marker"
if [[ '${kind}' == symlink ]]; then
  ln -s "$TEST_TMP/foreign" "$TEST_TMP/destination"
else
  mkdir -m 755 "$TEST_TMP/destination"
fi
export HERMES_STOCK_FAILURE_ROOT="$TEST_TMP/destination"
if stock_cleanup 73; then exit 31; else [[ "$?" == 73 ]]; fi
[[ -d "$original_root" && "$(cat "$TEST_TMP/foreign/marker")" == unrelated-untouched ]]
python3 -c '
import pathlib, stat, sys
parent = pathlib.Path(sys.argv[1])
assert not list(parent.glob("**/unboundchat-hermes-stock-failure.*"))
destination = parent / "destination"
if sys.argv[2] == "symlink": assert destination.is_symlink()
else: assert stat.S_IMODE(destination.stat().st_mode) == 0o755
' "$TEST_TMP" '${kind}'
`);
    expect(result.status, result.stderr).toBe(0);
    expect(result.stdout).toBe("");
    expect(JSON.parse(result.stderr)).toEqual({
      qualification: "stock_failure_log_retention", retained: false, failureCategory: "ValueError",
    });
    expect(result.stderr).not.toContain("unrelated-untouched");
  });

  it.each([false, true])("retains only a protected bounded owned failure log with truncation %s", async (large) => {
    const result = await shell(`
original_root="$run_root"
python3 -c 'import pathlib,sys; pathlib.Path(sys.argv[1]).write_bytes(b"synthetic-secret-url-content-" * int(sys.argv[2]))' "$relay_log" '${large ? 12000 : 1}'
if stock_cleanup 73; then exit 31; else [[ "$?" == 73 ]]; fi
[[ ! -e "$original_root" ]]
python3 -c '
import json, pathlib, stat, sys
parent = pathlib.Path(sys.argv[1])
artifacts = list(parent.glob("unboundchat-hermes-stock-failure.*"))
assert len(artifacts) == 1
artifact = artifacts[0]
assert stat.S_IMODE(artifact.stat().st_mode) == 0o700
assert {p.name for p in artifact.iterdir()} == {"relay-tail.log", "metadata.json"}
assert all(stat.S_IMODE(p.stat().st_mode) == 0o600 for p in artifact.iterdir())
original = b"synthetic-secret-url-content-" * int(sys.argv[2])
assert (artifact / "relay-tail.log").read_bytes() == original[-256 * 1024:]
assert json.loads((artifact / "metadata.json").read_text()) == {
    "qualification": "stock_failure_log", "originalExitCode": 73,
    "originalBytes": len(original), "retainedBytes": min(len(original), 256 * 1024),
    "truncated": len(original) > 256 * 1024, "ownedInstanceVerified": True,
    "relayWaitAttempted": False, "relayWaitStatus": None, "nativeOwnerRetirementClaim": False}
' "$TEST_TMP" '${large ? 12000 : 1}'
run_root=""
`);
    expect(result.status, result.stderr).toBe(0);
    expect(result.stdout).toBe("");
    expect(JSON.parse(result.stderr)).toEqual({
      qualification: "stock_failure_log_retention", retained: true,
      artifactBasename: expect.stringMatching(/^unboundchat-hermes-stock-failure\.[A-Za-z0-9_-]+$/),
    });
    expect(result.stderr).not.toContain("synthetic-secret-url-content");
  });

  it("keeps successful cleanup unchanged without a failure artifact", async () => {
    const result = await shell(`
original_root="$run_root"
stock_cleanup 0
[[ ! -e "$original_root" ]]
python3 -c 'import pathlib,sys; assert list(pathlib.Path(sys.argv[1]).iterdir()) == []' "$TEST_TMP"
run_root=""
`);
    expect(result.status, result.stderr).toBe(0);
    expect(result.stdout).toBe("");
    expect(result.stderr).toBe("");
  });

  it.each(["foreign-root", "symlink-log", "wrong-instance"])("refuses failure retention for %s and keeps original evidence", async (kind) => {
    const result = await shell(`
original_root="$run_root"
foreign="$TEST_TMP/foreign"
mkdir -m 700 "$foreign"
printf 'foreign-untouched' > "$foreign/marker"
case '${kind}' in
  foreign-root) run_root="$foreign"; relay_log="$foreign/marker" ;;
  symlink-log) rm "$relay_log"; ln -s "$foreign/marker" "$relay_log" ;;
  wrong-instance) stock_instance_id='${"b".repeat(64)}' ;;
esac
if stock_retain_failure 73; then exit 31; fi
[[ -d "$original_root" && "$(cat "$foreign/marker")" == foreign-untouched ]]
if [[ '${kind}' != foreign-root ]]; then
  if stock_cleanup 73; then exit 31; else [[ "$?" == 73 ]]; fi
  [[ -d "$original_root" ]]
fi
python3 -c 'import pathlib,sys; assert not list(pathlib.Path(sys.argv[1]).glob("unboundchat-hermes-stock-failure.*"))' "$TEST_TMP"
# The actual test owns both roots; cleanup here follows the refusal assertions.
run_root="$original_root"
relay_log="$original_root/relay.log"
`);
    expect(result.status, result.stderr).toBe(0);
    expect(result.stdout).toBe("");
    const records = result.stderr.trim().split("\n").map((line) => JSON.parse(line));
    expect(records).toEqual(Array.from({ length: kind === "foreign-root" ? 1 : 2 }, () => ({
      qualification: "stock_failure_log_retention", retained: false, failureCategory: "ValueError",
    })));
    expect(result.stderr).not.toContain("foreign-untouched");
  });

  it("asks the server to bind port zero unless explicitly overridden", async () => {
    const result = await shell(`
stock_choose_port
[[ "$relay_port" =~ ^[0-9]+$ ]]
[[ "$relay_port" == 0 && -z "$base_url" ]]
printf 'auto=%s\\n' "$relay_port"
HERMES_STOCK_PORT=19887 stock_choose_port
[[ "$relay_port" == 19887 ]]
printf 'override=%s\\n' "$relay_port"
`);
    expect(result.status, result.stderr).toBe(0);
    expect(result.stdout).toMatch(/^auto=\d+\noverride=19887\n$/);
  });

  it("does not choose a port held by another local listener", async () => {
    const server = createServer((_request, response) => response.end("foreign"));
    const listening = once(server, "listening");
    server.listen(0, "127.0.0.1");
    try {
      await listening;
      const address = server.address();
      if (address === null || typeof address === "string") throw new Error("missing_test_port");
      const result = await shell(`
stock_choose_port
[[ "$relay_port" != "$TEST_PORT" ]]
HERMES_STOCK_PORT="$TEST_PORT" stock_choose_port
[[ "$relay_port" == "$TEST_PORT" ]]
`, health, "200", "application/json", { TEST_PORT: String(address.port) });
      expect(result.status, result.stderr).toBe(0);
    } finally {
      server.closeAllConnections();
      if (server.listening) await new Promise<void>((resolve) => server.close(() => resolve()));
    }
  });

  it("is selected by the canonical relay runner", () => {
    expect(selectTestRuns(["test/stock-server-ownership.test.ts"])).toEqual([
      { config: "vitest.operations.config.ts", files: ["test/stock-server-ownership.test.ts"] },
    ]);
    expect(selectTestRuns(["test/stock-harness-ownership.test.ts"])).toEqual([
      { config: "vitest.config.ts", files: ["test/stock-harness-ownership.test.ts"] },
    ]);
  });

  it("can be sourced without side effects or changing shell options", () => {
    const result = spawnSync("bash", ["-c", 'before="$-"; before_home="$HOME"; before_hermes="${HERMES_HOME-}"; before_set="${HERMES_HOME+x}"; source "$1"; [[ "$before" == "$-" && -z "${run_root+x}" && "$HOME" == "$before_home" && "${HERMES_HOME-}" == "$before_hermes" && "${HERMES_HOME+x}" == "$before_set" ]]', "test", script]);
    expect(result.status).toBe(0);
    expect(result.stdout.toString()).toBe("");
  });

  it.each([
    ["success", "unset"], ["success", "inherited"],
    ["error", "unset"], ["error", "inherited"],
  ] as const)("isolates the stock Python entry for %s with %s home and restores after settlement", async (outcome, inherited) => {
    const dir = await mkdtemp(join(tmpdir(), "stock-home-main-test."));
    try {
      const result = spawnSync("python3", ["-B", "-c", homeProbe, stockPython, dir, outcome, inherited], {
        env: { ...process.env, TMPDIR: dir }, encoding: "utf8", timeout: 5000,
      });
      expect(result.status, result.stderr).toBe(0);
      if (outcome === "error") {
        const lines = result.stdout.split("\n");
        expect(lines).toHaveLength(3);
        const expectedSettlement = {
          qualification: "stock_original_task_settlement", count: 0, pending: 0, unknown: false,
          outcomes: { pending: 0, returned: 0, failed: 0, cancelled: 0 },
          executorJoin: "asyncio_run_before_home_cleanup",
        };
        expect(JSON.parse(lines[0]!)).toEqual(expectedSettlement);
        expect(lines.slice(1)).toEqual(["owned_main_contexts_joined", ""]);
      } else {
        expect(result.stdout).toBe("owned_main_contexts_joined\n");
      }
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });

  it("keeps concurrent Python homes private and joins each before cleanup", async (ctx) => {
    const endpoint = performance.now() + 5000;
    const workEndpoint = endpoint - 1000;
    const dir = await mkdtemp(join(tmpdir(), "stock-home-concurrent."));
    type OwnedChild = {
      child: ReturnType<typeof spawn>;
      closed: Promise<void>;
      joined: boolean;
      exit: { code: number | null; signal: NodeJS.Signals | null } | null;
      errors: unknown[];
    };
    const children: OwnedChild[] = [];
    type EntryOutcome = { value: string } | { error: unknown };
    const entries: { outcome: Promise<EntryOutcome>; cancel: () => void; settled: () => boolean }[] = [];
    const cleanupFailures: unknown[] = [];
    let closing: Promise<unknown[]> | null = null;
    let body: Promise<unknown[]> | null = null;
    let bodySettled = false;
    const waitJoined = async (owner: OwnedChild, ceiling: number): Promise<boolean> => {
      if (owner.joined) return true;
      const remaining = Math.min(ceiling, endpoint - performance.now());
      if (remaining <= 0) return false;
      let timer: ReturnType<typeof setTimeout> | undefined;
      try {
        return await Promise.race([
          owner.closed.then(() => true),
          new Promise<boolean>((resolve) => { timer = setTimeout(() => resolve(false), remaining); }),
        ]);
      } finally {
        if (timer !== undefined) clearTimeout(timer);
      }
    };
    const cleanup = (): Promise<unknown[]> => closing ??= (async () => {
      // Cancel every retained line observer, including first-launch setup failures.
      for (const entry of entries) {
        try { entry.cancel(); } catch (error) { cleanupFailures.push(error); }
      }
      const outcomes = await Promise.allSettled(children.map(async (owner): Promise<unknown[]> => {
        const failures: unknown[] = [];
        try { if (!owner.child.stdin!.writableEnded) owner.child.stdin!.end(); } catch (error) { failures.push(error); }
        if (!await waitJoined(owner, 250) && endpoint > performance.now()) {
          try { owner.child.kill("SIGTERM"); } catch (error) { failures.push(error); }
          if (!await waitJoined(owner, 250) && endpoint > performance.now()) {
            try { owner.child.kill("SIGKILL"); } catch (error) { failures.push(error); }
            await waitJoined(owner, endpoint - performance.now());
          }
        }
        if (!owner.joined) failures.push(new Error("stock_home_original_child_join_unknown"));
        failures.push(...owner.errors);
        if (owner.exit !== null && (owner.exit.code !== 0 || owner.exit.signal !== null)) {
          failures.push(new Error("stock_home_original_child_exit_failed"));
        }
        return failures;
      }));
      // cancel() settles every original reader; no orphan first-data promise.
      const settledEntries = entries.filter((entry) => entry.settled());
      if (settledEntries.length !== entries.length) cleanupFailures.push(new Error("stock_home_original_reader_join_unknown"));
      const entryOutcomes = await Promise.all(settledEntries.map((entry) => entry.outcome));
      cleanupFailures.push(...outcomes.flatMap((outcome) => outcome.status === "fulfilled" ? outcome.value : [outcome.reason]));
      for (const outcome of entryOutcomes) if ("error" in outcome) cleanupFailures.push(outcome.error);
      return cleanupFailures;
    })().catch((error: unknown) => { cleanupFailures.push(error); return cleanupFailures; });
    const onAbort = () => { void cleanup(); }; // Outcome retained and asserted by body/finish below.
    ctx.signal.addEventListener("abort", onAbort, { once: true });
    // Register the original cleanup BEFORE the first spawn, including timeout.
    ctx.onTestFinished(async () => {
      const failures = [...await cleanup()];
      if (body !== null && !bodySettled) {
        const remaining = endpoint - performance.now();
        if (remaining > 0) {
          let timer: ReturnType<typeof setTimeout> | undefined;
          try {
            const original = await Promise.race([
              body,
              new Promise<null>((resolve) => { timer = setTimeout(() => resolve(null), remaining); }),
            ]);
            if (original !== null) failures.push(...original);
          } finally {
            if (timer !== undefined) clearTimeout(timer);
          }
        }
        if (!bodySettled) failures.push(new Error("stock_home_original_body_join_unknown"));
      }
      ctx.signal.removeEventListener("abort", onAbort);
      if (children.every((owner) => owner.joined) && entries.every((entry) => entry.settled()) && bodySettled) {
        try { await rm(dir, { recursive: true, force: true }); } catch (error) { failures.push(error); }
      }
      if (failures.length !== 0) throw new AggregateError(failures, "stock_home_finish_cleanup_failure");
    });
    const launch = (): OwnedChild => {
      ctx.signal.throwIfAborted();
      if (closing !== null || performance.now() >= workEndpoint) throw new Error("stock_home_launch_after_work_boundary");
      const child = spawn("python3", ["-B", "-c", homeProbe, stockPython, dir, "hold", "inherited"], {
        env: { ...process.env, TMPDIR: dir }, stdio: ["pipe", "pipe", "pipe"],
      });
      let resolveClose: () => void = () => undefined;
      const owner: OwnedChild = { child, joined: false, exit: null, errors: [],
        closed: new Promise<void>((resolve) => { resolveClose = resolve; }) };
      children.push(owner);
      child.once("exit", (code, signal) => { owner.exit = { code, signal }; });
      child.on("error", (error) => { owner.errors.push(error); });
      for (const stream of [child.stdin!, child.stdout!, child.stderr!]) {
        stream.on("error", (error) => { owner.errors.push(error); });
      }
      child.once("close", () => { owner.joined = true; resolveClose(); });
      return owner;
    };
    const line = (owner: OwnedChild): Promise<EntryOutcome> => {
      let cancel: () => void = () => undefined;
      let readerSettled = false;
      const original = new Promise<string>((resolve, reject) => {
        let pending: Buffer = Buffer.alloc(0);
        let settled = false;
        const finish = (error?: unknown, value?: string) => {
          if (settled) return;
          settled = true;
          readerSettled = true;
          clearTimeout(timer);
          owner.child.stdout!.off("data", data);
          owner.child.stdout!.off("end", ended);
          owner.child.stdout!.off("error", failed);
          ctx.signal.removeEventListener("abort", aborted);
          if (error !== undefined) reject(error); else resolve(value!);
        };
        const data = (chunk: Buffer) => {
          if (pending.length + chunk.length > 4096) { finish(new Error("stock_home_line_byte_cap")); return; }
          pending = Buffer.concat([pending, chunk]);
          const newline = pending.indexOf(10);
          if (newline !== -1) finish(undefined, pending.subarray(0, newline).toString("utf8"));
        };
        const ended = () => finish(new Error("stock_home_child_closed_before_line"));
        const failed = (error: unknown) => finish(error);
        const aborted = () => finish(new Error("stock_home_case_aborted"));
        cancel = () => finish(new Error("stock_home_entry_cancelled_before_settlement"));
        const timer = setTimeout(() => finish(new Error("stock_home_line_deadline")),
          Math.max(0, workEndpoint - performance.now()));
        owner.child.stdout!.on("data", data);
        owner.child.stdout!.once("end", ended);
        owner.child.stdout!.once("error", failed);
        ctx.signal.addEventListener("abort", aborted, { once: true });
        if (ctx.signal.aborted) aborted();
      });
      const outcome = original.then(value => ({ value }), error => ({ error }));
      entries.push({ outcome, cancel, settled: () => readerSettled });
      return outcome;
    };
    body = (async () => {
      const failures: unknown[] = [];
      try {
        const first = launch();
        const firstOutcome = line(first); // Retain before any later spawn can fail.
        const second = launch();
        const secondOutcome = line(second);
        const observations = await Promise.all([firstOutcome, secondOutcome]);
        for (const observation of observations) if ("error" in observation) failures.push(observation.error);
        if (failures.length !== 0) throw new AggregateError(failures, "stock_home_entry_failure");
        const homes = observations.map((observation) => {
          if (!("value" in observation)) throw new Error("stock_home_entry_missing");
          const value: unknown = JSON.parse(observation.value);
          if (value === null || typeof value !== "object" || Object.keys(value).sort().join(",") !== "home,mode") {
            throw new Error("stock_home_entry_shape_invalid");
          }
          const entry = value as { home: unknown; mode: unknown };
          if (typeof entry.home !== "string" || entry.mode !== 0o700) throw new Error("stock_home_entry_fields_invalid");
          return entry.home;
        });
        expect(new Set(homes).size).toBe(2);
        expect(children.every((owner) => !owner.joined && owner.exit === null)).toBe(true);
        first.child.stdin!.end();
        expect(await waitJoined(first, workEndpoint - performance.now())).toBe(true);
        expect(first.exit).toEqual({ code: 0, signal: null });
        await expect(stat(homes[0]!)).rejects.toThrow();
        expect(await readFile(join(homes[1]!, "owned-marker"), "utf8")).toBe("owned");
        second.child.stdin!.end();
        expect(await waitJoined(second, workEndpoint - performance.now())).toBe(true);
        expect(second.exit).toEqual({ code: 0, signal: null });
        await expect(stat(homes[1]!)).rejects.toThrow();
      } catch (error) {
        failures.push(error);
      } finally {
        failures.push(...await cleanup());
      }
      return failures;
    })().then(
      (failures) => { bodySettled = true; return failures; },
      (error: unknown) => { bodySettled = true; return [error]; },
    );
    const failures = await body;
    if (failures.length !== 0) throw new AggregateError(failures, "stock_home_owned_case_failure");
  });

  it("accepts only the owned identity while the child is alive", async () => {
    const result = await shell(fakeCurl + `
relay_pid=$BASHPID
stock_wait_ready 1
grep -F -- "$base_url/__stock/health" "$run_root/request" >/dev/null
if grep -F -- "$stock_instance_id" "$run_root/request"; then exit 7; fi
relay_pid=""
printf 'ready\\n'
`);
    expect(result.status, result.stderr).toBe(0);
    expect(result.stdout).toBe("ready\n");
  });

  it.each([
    ["generic foreign listener", '{"ready":true}'],
    ["wrong identity", JSON.stringify({ ready: true, instanceId: "b".repeat(64) })],
    ["malformed JSON", '{"ready":true'],
    ["wrong ready type", JSON.stringify({ ready: 1, instanceId: identity })],
    ["false ready", JSON.stringify({ ready: false, instanceId: identity })],
    ["extra fields", JSON.stringify({ ready: true, instanceId: identity, extra: true })],
    ["duplicate keys", `{"ready":false,"ready":true,"instanceId":"${identity}"}`],
    ["array", `[${health}]`],
    ["null", "null"],
    ["non-string identity", '{"ready":true,"instanceId":123}'],
    ["trailing content", health + " unexpected"],
    ["oversized body", health + " ".repeat(4096)],
    ["excessive nesting", "[".repeat(1100) + "]".repeat(1100)],
  ])("rejects %s without reaching business work", async (_, body) => {
    const result = await shell(fakeCurl + `
relay_pid=$BASHPID
if stock_wait_ready 1; then printf 'BUSINESS_CALLED'; fi
relay_pid=""
`, body);
    expect(result.status, result.stderr).toBe(0);
    expect(result.stdout).toBe("");
    expect(result.stderr).toBe("Stock relay did not prove this run's readiness.\nowned-run-log\n");
  });

  it.each([["302", "application/json"], ["503", "application/json"], ["200", "text/html"]])(
    "rejects HTTP status %s and content type %s", async (status, contentType) => {
      const result = await shell(fakeCurl + 'relay_pid=$BASHPID\nif stock_wait_ready 1; then echo BUSINESS_CALLED; fi\nrelay_pid=""', health, status, contentType);
      expect(result.stdout).toBe("");
      expect(result.stderr).toContain("did not prove");
    },
  );

  it("rejects curl failure even if its partial output contains a matching proof", async () => {
    const result = await shell(fakeCurl + `
curl() { printf '%s\\n200\\napplication/json' "$TEST_RESPONSE"; return 18; }
relay_pid=$BASHPID
if stock_wait_ready 1; then echo BUSINESS_CALLED; fi
relay_pid=""
`);
    expect(result.stdout).toBe("");
    expect(result.stderr).toContain("did not prove");
  });

  it("fails before the first probe if the child already exited", async () => {
    const result = await shell(`
(exit 73) &
relay_pid=$!
wait "$relay_pid" || true
curl() { echo PROBED >&2; }
stock_wait_ready
echo BUSINESS_CALLED
`);
    expect(result.status).toBe(1);
    expect(result.stdout).toBe("");
    expect(result.stderr).toBe("Stock relay exited before readiness.\nowned-run-log\n");
  });

  it("rechecks liveness after a matching response when the child exits during the probe", async () => {
    const result = await shell(`
mkfifo "$run_root/release" "$run_root/exited"
(
  read -r _ < "$run_root/release"
  printf 'exited\\n' > "$run_root/exited"
) &
relay_pid=$!
curl() {
  printf 'exit\\n' > "$run_root/release"
  read -r _ < "$run_root/exited"
  # Synchronize with actual child exit; no timing-dependent sleep.
  deadline=$((SECONDS + 2))
  while kill -0 "$relay_pid" 2>/dev/null; do
    ((SECONDS < deadline)) || return 1
  done
  printf '%s\\n200\\napplication/json' "$TEST_RESPONSE"
}
stock_wait_ready
echo BUSINESS_CALLED
`);
    expect(result.status, result.stderr).toBe(1);
    expect(result.stdout).toBe("");
    expect(result.stderr).toBe("Stock relay exited during readiness.\nowned-run-log\n");
  });

  it.each(["owned", "foreign", "contracts-fail"])("guards the stock entrypoint for an %s response and passes the binding to the child", async (mode) => {
    const result = await shell(`
stock_use_snapshot() { :; }
stock_prepare_cache() {
  relay_root="$run_root/fixture"
  mkdir -p "$relay_root/node_modules/.bin"
  mkfifo "$run_root/started" "$run_root/release"
  cat > "$relay_root/node_modules/.bin/wrangler" <<'WRANGLER'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$@" > "$OWNED_RUN/args"
printf 'owned-child-log\\nReady on http://127.0.0.1:19887\\n'
printf 'started\\n' > "$OWNED_RUN/started"
read -r _ < "$OWNED_RUN/release"
WRANGLER
  chmod +x "$relay_root/node_modules/.bin/wrangler"
  export OWNED_RUN="$run_root"
  python_command=(stock_business)
}
stock_business() {
  [[ "$TMPDIR" == "$run_root" ]]
  [[ "$HOME" == "$caller_home" && "\${HERMES_HOME-}" == "$caller_hermes" ]]
  if [[ "$1" == "$relay_root/test/test_stock_cohorts.py" ]]; then
    [[ "$#" == 2 && "$2" == -v && ! -e "$run_root/check-order" ]]
    printf 'cohorts' > "$run_root/check-order"
    return
  fi
  if [[ "$1" == "$relay_root/test/test_stock_cache_cleanup.py" ]]; then
    [[ "$#" == 2 && "$2" == -v ]]
    [[ "$(cat "$run_root/check-order")" == cohorts ]]
    printf 'cleanup' > "$run_root/check-order"
    return
  fi
  if [[ "$1" == "$relay_root/test/test_stock_fixture_lifecycle.py" ]]; then
    [[ "$#" == 2 && "$2" == -v ]]
    [[ "$(cat "$run_root/check-order")" == cleanup ]]
    printf 'contracts' > "$run_root/check-order"
    printf 'CONTRACTS_CALLED\\n'
    [[ '${mode}' != contracts-fail ]] || return 71
  else
    [[ "$1" == "$relay_root/test/stock-hermes-v2026.8.31.py" ]]
    [[ "$(cat "$run_root/check-order")" == contracts ]]
    printf 'BUSINESS_CALLED\\n'
  fi
}
curl() {
  read -r _ < "$run_root/started"
  python3 -c '
import pathlib, sys
args = pathlib.Path(sys.argv[1]).read_text().splitlines()
assert args[0] == "dev"
assert args[args.index("--var") + 1] == "STOCK_INSTANCE_ID:" + sys.argv[2]
assert args[args.index("--persist-to") + 1] == sys.argv[3]
assert args[args.index("--inspector-port") + 1] == "0"
assert args[args.index("--port") + 1] == "0"
assert "--local" in args
' "$run_root/args" "$stock_instance_id" "$state_root" || return 1
  if [[ '${mode}' != foreign ]]; then
    printf '{"ready":true,"instanceId":"%s"}\\n200\\napplication/json' "$stock_instance_id"
  else
    # Child exits before responding, as Wrangler does for an occupied port.
    printf 'exit\\n' > "$run_root/release"
    deadline=$((SECONDS + 2))
    while kill -0 "$relay_pid" 2>/dev/null; do
      ((SECONDS < deadline)) || return 1
    done
    printf '{"ready":true}\\n200\\napplication/json'
  fi
}
caller_home="$HOME"
caller_hermes="\${HERMES_HOME-}"
caller_tmp="\${TMPDIR-}"
caller_tmp_set="\${TMPDIR+x}"
TMPDIR="$TEST_TMP" stock_main
[[ "$HOME" == "$caller_home" && "\${HERMES_HOME-}" == "$caller_hermes" && "\${TMPDIR-}" == "$caller_tmp" && "\${TMPDIR+x}" == "$caller_tmp_set" ]]
`);
    expect(result.status, result.stderr).toBe(mode === "owned" ? 0 : mode === "contracts-fail" ? 71 : 1);
    expect(result.stdout).toMatch(mode === "owned"
      ? /^Stock relay listener: http:\/\/127\.0\.0\.1:\d+\nCONTRACTS_CALLED\nBUSINESS_CALLED\n$/
      : mode === "contracts-fail"
        ? /^Stock relay listener: http:\/\/127\.0\.0\.1:\d+\nCONTRACTS_CALLED\n$/
        : /^$/);
    if (mode === "foreign") {
      const prefix = "Stock relay exited during readiness.\nowned-child-log\nReady on http://127.0.0.1:19887\n";
      expect(result.stderr.slice(0, prefix.length)).toBe(prefix);
      expect(JSON.parse(result.stderr.slice(prefix.length))).toEqual({
        qualification: "stock_failure_log_retention", retained: true,
        artifactBasename: expect.stringMatching(/^unboundchat-hermes-stock-failure\.[A-Za-z0-9_-]+$/),
      });
    } else if (mode === "contracts-fail") {
      expect(JSON.parse(result.stderr)).toEqual({
        qualification: "stock_failure_log_retention", retained: true,
        artifactBasename: expect.stringMatching(/^unboundchat-hermes-stock-failure\.[A-Za-z0-9_-]+$/),
      });
    } else {
      expect(result.stderr).toBe("");
    }
  });

  it("isolates concurrent identities, logs, state, and cleanup", async () => {
    const dir = await mkdtemp(join(tmpdir(), "stock-ownership-concurrent."));
    const start = () => {
      const child = spawn("bash", ["-c", `set -euo pipefail
source "$STOCK_SCRIPT"
stock_tmp_root="$TEST_TMP"
relay_pid=""
trap stock_cleanup EXIT
stock_init_run
printf '%s' "$stock_instance_id" > "$relay_log"
printf '%s' "$stock_instance_id" > "$state_root/marker"
printf '%s\\n' "$run_root"
read -r _
`], { env: { ...process.env, STOCK_SCRIPT: script, TEST_TMP: dir }, stdio: ["pipe", "pipe", "pipe"] });
      return child;
    };
    const children = [start(), start()];
    try {
      const roots = await Promise.all(children.map(async (child) => {
        const [data] = await once(child.stdout, "data");
        return String(data).trim();
      }));
      expect(new Set(roots).size).toBe(2);
      const ids = await Promise.all(roots.map((root) => readFile(join(root, "relay.log"), "utf8")));
      expect(ids.every((id) => /^[0-9a-f]{64}$/.test(id))).toBe(true);
      expect(new Set(ids).size).toBe(2);
      const firstExit = once(children[0]!, "exit");
      children[0]!.stdin.end("done\n");
      expect((await firstExit)[0]).toBe(0);
      await expect(readFile(join(roots[0]!, "relay.log"))).rejects.toThrow();
      expect(await readFile(join(roots[1]!, "relay.log"), "utf8")).toBe(ids[1]);
      expect(await readFile(join(roots[1]!, "state/marker"), "utf8")).toBe(ids[1]);
      const secondExit = once(children[1]!, "exit");
      children[1]!.stdin.end("done\n");
      expect((await secondExit)[0]).toBe(0);
      await expect(readFile(join(roots[1]!, "state/marker"))).rejects.toThrow();
    } finally {
      for (const child of children) if (child.exitCode === null) child.kill();
      await rm(dir, { recursive: true, force: true });
    }
  });

  it("leaves an actual foreign listener alive and sends it only health requests", async () => {
    const requests: string[] = [];
    const server = createServer((request, response) => {
      requests.push(`${request.method} ${request.url}`);
      response.writeHead(200, { "content-type": "application/json" });
      response.end('{"ready":true}');
    });
    const listening = once(server, "listening");
    server.listen(0, "127.0.0.1");
    try {
      await listening;
      const address = server.address();
      if (address === null || typeof address === "string") throw new Error("missing_test_port");
      // Asynchronous child execution lets this process serve the synthetic HTTP.
      const dir = await mkdtemp(join(tmpdir(), "stock-ownership-listener."));
      try {
        const child = spawn("bash", ["-c", setup + `
mkfifo "$run_root/release"
(read -r _ < "$run_root/release") &
relay_pid=$!
base_url="http://127.0.0.1:$TEST_PORT"
stock_wait_ready 1
echo BUSINESS_CALLED
`], { env: { ...process.env, STOCK_SCRIPT: script, TEST_TMP: dir, TEST_ID: identity, TEST_PORT: String(address.port) } });
        let stdout = "";
        child.stdout.on("data", (data) => { stdout += String(data); });
        expect((await once(child, "exit"))[0]).toBe(1);
        expect(stdout).toBe("");
        expect(requests).toEqual(["GET /__stock/health"]);
        expect(server.listening).toBe(true);
        expect((await fetch(`http://127.0.0.1:${address.port}/__stock/health`)).status).toBe(200);
      } finally {
        await rm(dir, { recursive: true, force: true });
      }
    } finally {
      server.closeAllConnections();
      if (server.listening) await new Promise<void>((resolve) => server.close(() => resolve()));
    }
  });
});

describe("local pinned stock source",() => {
  const pin="91483c6294d6e4cfc28ea18bf97badff33eb82e0";
  const localSetup=`
source_root="$run_root/local-source"
cache_root="$run_root/cache"
mkdir -p "$source_root/.git"
printf '[tool.uv]\\n' > "$source_root/pyproject.toml"
printf 'version = 1\\n' > "$source_root/uv.lock"
hermes_commit="${pin}"
export HERMES_STOCK_LOCAL_ONLY=1 HERMES_STOCK_LOCAL_CHECKOUT="$source_root"
export HERMES_STOCK_PYTHON=/usr/bin/true
# Only synthetic metadata probes are allowed. No real Git, SDK or installer runs.
git() {
  case "$*" in
    *"rev-parse HEAD"*) printf '%s\\n' "$TEST_PIN" ;;
    *"diff --quiet"*) return "\${TEST_DIRTY:-0}" ;;
    *) printf 'forbidden_git_operation\\n' >&2; return 97 ;;
  esac
}
uv() {
  case "$*" in
    'export --frozen --no-dev --no-hashes --no-emit-project --project '*) echo fixture==1 ;;
    'pip check --python /usr/bin/true') return 0 ;;
    *) printf 'forbidden_install\\n' >&2; return 98 ;;
  esac
}
pip() { printf 'forbidden_install\\n' >&2; return 98; }
`;
  it("uses the checked local pin and already selected interpreter",async () => {
    const result=await shell(localSetup+`
stock_prepare_cache
[[ "\${python_command[*]}" == /usr/bin/true ]]
[[ ! -e "$run_root/local-source/touched" ]]
`,health,"200","application/json",{TEST_PIN:pin});
    expect(result.status,result.stderr).toBe(0);
    expect(result.stdout).toBe("");
  });
  it.each([
    ["0".repeat(40),"0","pinned source is missing or changed"],
    [pin,"1","pinned source has tracked changes"],
  ])("refuses an unverified checkout (%s,%s)",async (head,dirty,message) => {
    const result=await shell(localSetup+"stock_prepare_cache\n",health,"200","application/json",{TEST_PIN:head,TEST_DIRTY:dirty});
    expect(result.status).toBe(1);
    expect(result.stderr).toContain(message);
    expect(result.stderr).not.toContain("forbidden_git_operation");
    expect(result.stderr).not.toContain("forbidden_install");
  });
  it.each([
    "29112bef099274229cadff79cdff7bf7b99c4b77",
    "d923a5eb487a17c0a68801bba9ef0f56c81040a8",
    "3f0131b491b879ad1e09a660e94d8065175bb747",
  ])("uses the caller's full pin in local-only main (%s)", async (head) => {
    const result = await shell(localSetup + `
export HERMES_STOCK_EXPECTED_COMMIT="$TEST_PIN"
stock_start_relay() { printf 'checked_pin=%s\\n' "$hermes_commit"; }
stock_wait_ready() { :; }
stock_main
`, health, "200", "application/json", { TEST_PIN: head });
    expect(result.status, result.stderr).toBe(0);
    expect(result.stdout).toContain(`checked_pin=${head}`);
  });
  it.each(["main", "d923a5eb", "", "0".repeat(39)])("refuses an incomplete local pin (%s)", async (head) => {
    const result = await shell(localSetup + `
export HERMES_STOCK_EXPECTED_COMMIT="$TEST_PIN"
stock_start_relay() { printf 'forbidden_listener\\n'; }
stock_main
`, health, "200", "application/json", { TEST_PIN: head });
    expect(result.status).toBe(1);
    expect(result.stdout).not.toContain("forbidden_listener");
  });
});

function cacheShell(code: string, extraEnv: Record<string, string> = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'stock-cache-'));
  try {
    return spawnSync('bash', ['-c', `set -euo pipefail
source test/run-stock-hermes.sh
stock_use_snapshot() { :; } # These cases mock cache preparation; snapshot publication has stdlib contracts.
repo_root="$PWD/.."
relay_root="$PWD"
cache_root="$TEST_ROOT/cache"
source_root="$cache_root/source"
venv_root="$cache_root/venv"
hermes_commit=d923a5eb487a17c0a68801bba9ef0f56c81040a8
${code}`], { encoding: 'utf8', timeout: 5000, env: {
      PATH: process.env.PATH, HOME: dir, TMPDIR: dir, TEST_ROOT: dir, ...extraEnv,
    } });
  } finally { rmSync(dir, { recursive: true, force: true }); }
}

it('prepares the second immutable pin in a separate cache without launching a relay', () => {
  const result = cacheShell(`
stock_prepare_cache() {
  [[ "$hermes_commit" == bf0203a794a07aac3ff764972ab9087baa4e4f4e ]]
  [[ "$cache_root" == "$TEST_ROOT/native" && "$source_root" == "$cache_root/source" && "$venv_root" == "$cache_root/venv" ]]
}
stock_choose_port() { echo forbidden_listener >&2; return 97; }
export HERMES_STOCK_CACHE_ROOT="$TEST_ROOT/minimum" HERMES_STOCK_NATIVE_CACHE_ROOT="$TEST_ROOT/native"
stock_main --prepare-native
`);
  expect(result.status, result.stderr).toBe(0);
  expect(result.stdout.trim()).toBe('Stock native Hermes prepared: v0.22.5 (bf0203a794a07aac3ff764972ab9087baa4e4f4e)');
});

it('retains the minimum pin and sends the selected latest release to native cases', () => {
  const result = cacheShell(`
stock_prepare_cache() {
  if [[ "\${stock_latest_mode:-0}" == 1 ]]; then
    [[ "$hermes_commit" == aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ]]
  elif [[ "$stock_command_mode" == --prepare-native ]]; then
    [[ "$hermes_commit" == bf0203a794a07aac3ff764972ab9087baa4e4f4e ]]
  else
    [[ "$hermes_commit" == d923a5eb487a17c0a68801bba9ef0f56c81040a8 ]]
  fi
  python_command=(true)
}
stock_start_relay() { :; }
stock_wait_ready() { :; }
git() { [[ "$1" == ls-remote ]]; printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\trefs/tags/v0.22.99\\n'; }
credential_run() {
  [[ "\${stock_latest_mode:-0}" == 1 && "$2" == --concurrency=2 && "$3" == --reporter=junit && "$#" == 18 ]]
  [[ "$5" == '--test-name-pattern=v0\\.22\\.5|real stock|stock venv|stock configuration' ]]
  [[ "\${*:6}" == "\${stock_latest_credential_files[*]/#/$repo_root/}" ]]
  [[ "$UNBOUND_TEST_HERMES_UPSTREAM" == "$TEST_ROOT/latest/v0.22.99/source" && "$UNBOUND_TEST_HERMES_PYTHON" == true ]]
  [[ "$UNBOUND_TEST_HERMES_NATIVE_UPSTREAM" == "$UNBOUND_TEST_HERMES_UPSTREAM" && "$UNBOUND_TEST_HERMES_NATIVE_PYTHON" == true ]]
  [[ "$HERMES_STOCK_CACHE_ROOT" == "$TEST_ROOT/latest/v0.22.99" && "$HERMES_STOCK_NATIVE_CACHE_ROOT" == "$HERMES_STOCK_CACHE_ROOT" ]]
  { echo '<testsuites>'
    for f in "\${@:6}"; do echo "<testsuite><testcase file=\\"\${f#$repo_root/connector/}\\" name=\\"v0.22.5\\"/></testsuite>"; done
    echo '</testsuites>'; } > "$run_root/latest-credentials.xml"
  echo latest_credentials_called
}
bash() {
  [[ "$1" == "$repo_root/connector/test/helpers/run-stock-tests.sh" ]]
  if [[ "$4" == "--reporter-outfile=$run_root/latest-credentials.xml" ]]; then credential_run "$@"; return; fi
  # 7 PR-gate stock-approval files, then the 4 latest-only files by explicit path.
  [[ "$2" == --concurrency=2 && "$3" == --reporter=junit && "$#" == 15 ]]
  [[ "$4" == "--reporter-outfile=$run_root/latest-connector.xml" ]]
  [[ "$5" == "$repo_root/connector/test/e2e/stock-approval-always.test.ts" ]]
  [[ "\${11}" == "$repo_root/connector/test/e2e/stock-approval-session.test.ts" ]]
  [[ "\${12}" == "$repo_root/connector/test/e2e/stock-approval-latest/delegated-card-gap.latest.ts" ]]
  [[ "\${15}" == "$repo_root/connector/test/e2e/stock-approval-latest/delegated-typed.latest.ts" ]]
  { echo '<testsuites>'
    for f in "\${@:12}"; do echo "<testsuite file=\\"\${f#$repo_root/connector/}\\" failures=\\"0\\" skipped=\\"0\\"><testcase name=\\"case \${f##*/}\\"/></testsuite>"; done
    echo '</testsuites>'; } > "$run_root/latest-connector.xml"
  [[ "$UNBOUND_TEST_HERMES_NATIVE_UPSTREAM" == "$TEST_ROOT/latest/v0.22.99/source" ]]
  [[ "$UNBOUND_TEST_HERMES_NATIVE_PYTHON" == true ]]
  [[ "$UNBOUND_TEST_HERMES_UPSTREAM" == "$UNBOUND_TEST_HERMES_NATIVE_UPSTREAM" ]]
  echo latest_native_called
}
export HERMES_STOCK_CACHE_ROOT="$TEST_ROOT/minimum" HERMES_STOCK_LATEST_CACHE_ROOT="$TEST_ROOT/latest"
export HERMES_STOCK_NATIVE_CACHE_ROOT="$TEST_ROOT/native"
stock_main
stock_main --prepare-native
echo pinned_runs_done
stock_main --latest-release
`);
  expect(result.status, result.stderr).toBe(0);
  expect(result.stdout).toContain('latest_native_called');
  expect(result.stdout).toContain('Latest-only case ran: case delegated-typed.latest.ts');
  expect(result.stdout).toContain('Latest-only cases ran: 4 of 4');
  const [pinned, latest] = result.stdout.split('pinned_runs_done\n');
  expect(pinned).not.toMatch(/latest_native_called|latest_credentials_called|Credential cases/);
  expect(latest).toMatch(/Latest-only cases ran: 4 of 4\nCredential cases, second slot: v0\.22\.99 \(a{40}\)\nlatest_credentials_called\n/);
  expect(latest!.match(/^Credential cases passed: 1 in \/\S+\.test\.ts$/gm)).toHaveLength(13);
});

it('lists every credential file of the newest-release run, and each one exists', async () => {
  const result = cacheShell(`printf '%s\\n' "\${stock_latest_credential_files[@]}"`);
  expect(result.status, result.stderr).toBe(0);
  const listed = result.stdout.trim().split('\n');
  expect(new Set(listed).size).toBe(13);
  const repo = new URL('../../', import.meta.url);
  for (const path of listed) expect((await stat(new URL(path, repo))).isFile(), path).toBe(true);
  const groups = (await readdir(new URL('connector/test/e2e-layer/', repo)))
    .filter(name => /^agent-credentials(-[a-z])?\.test\.ts$/.test(name));
  expect(groups).toHaveLength(8);
  expect(listed).toEqual(expect.arrayContaining(groups.map(name => `connector/test/e2e-layer/${name}`)));
});

it('credential evidence is red unless every listed file has a passed case and none failed', () => {
  const result = cacheShell(`
files=("\${stock_latest_credential_files[@]/#/$repo_root/}")
last="\${files[12]##*/}"
# Bun writes a case removed by the name filter as <skipped/>, next to the cases that ran.
cases() { printf '<testcase file="%s" name="ran"/><testcase file="%s" name="filtered"><skipped/></testcase>' "$1" "$1"; }
report() {
  { echo '<testsuites>'
    for f in "\${files[@]}"; do
      path="\${f#$repo_root/connector/}"
      if [[ "\${f##*/}" != "$last" ]]; then cases "$path"; else "$1" "$path"; fi
    done
    echo '</testsuites>'; } > "$TEST_ROOT/r.xml"
}
absent() { :; }
filtered() { printf '<testcase file="%s" name="filtered"><skipped/></testcase>' "$1"; }
failed() { cases "$1"; printf '<testcase file="%s" name="bad"><failure/></testcase>' "$1"; }
errored() { cases "$1"; printf '<testcase file="%s" name="bad"><error/></testcase>' "$1"; }
check() { if stock_latest_credential_evidence "$TEST_ROOT/$1" "$repo_root/connector" "\${files[@]}"; then echo "green:$2"; else echo "red:$2"; fi; }
for kind in cases absent filtered failed errored; do report "$kind"; check r.xml "$kind"; done
check missing.xml no_report
`);
  expect(result.status, result.stderr).toBe(0);
  expect(result.stdout.split('\n').filter(line => /^(green|red):/.test(line)))
    .toEqual(['green:cases', 'red:absent', 'red:filtered', 'red:failed', 'red:errored', 'red:no_report']);
  const red = result.stderr.split('\n').filter(line => line.startsWith('stock_latest_credentials_not_passed: '));
  expect(red).toHaveLength(5);
  for (const line of red.slice(0, 4)) expect(line).toMatch(/: \/\S+\/connector\/test\/core\/sweep-credentials\.test\.ts$/);
  expect(red[4]).toContain('no completion report');
});

it('latest-only evidence is red unless every listed case passed once, by title', () => {
  const result = cacheShell(`
files=("\${stock_latest_only_cases[@]/#/$repo_root/}")
suite() { printf '<testsuite file="test/e2e/stock-approval-latest/%s" failures="0" skipped="0">%s</testsuite>' "$1" "$2"; }
report() { { echo '<testsuites>'; for f in "\${files[@]}"; do suite "\${f##*/}" "$("$1" "\${f##*/}")"; done; echo '</testsuites>'; } > "$TEST_ROOT/r.xml"; }
ran() { printf '<testcase name="title %s"/>' "$1"; }
none() { :; }
skip_typed() { if [[ "$1" == delegated-typed.latest.ts ]]; then printf '<testcase name="x"><skipped/></testcase>'; else ran "$1"; fi; }
check() { if stock_latest_only_evidence "$TEST_ROOT/$1" "$repo_root/connector" "\${files[@]}"; then echo "green:$2"; else echo "red:$2"; fi; }
report ran; check r.xml all_ran
report none; check r.xml zero_cases
report skip_typed; check r.xml one_skipped
echo '<testsuites><testsuite file="test/e2e/stock-approval-parallel.test.ts"><testcase name="p"/></testsuite></testsuites>' > "$TEST_ROOT/r.xml"; check r.xml titles_absent
check missing.xml no_report
`);
  expect(result.status, result.stderr).toBe(0);
  expect(result.stdout).toContain('Latest-only case ran: title delegated-card-gap.latest.ts');
  expect(result.stdout.split('\n').filter(line => /^(green|red):/.test(line)))
    .toEqual(['green:all_ran', 'red:zero_cases', 'red:one_skipped', 'red:titles_absent', 'red:no_report']);
  const red = result.stderr.split('\n').filter(line => line.startsWith('stock_latest_only_not_run: '));
  expect(red).toHaveLength(4);
  expect(red[1]).toMatch(/: \/\S+\/connector\/test\/e2e\/stock-approval-latest\/delegated-typed\.latest\.ts$/);
  expect(red[3]).toContain('no completion report');
});

const cacheSetup = `
mkdir -p "$source_root/.git"
cat > "$source_root/pyproject.toml" <<'TOML'
[project]
dependencies = ["pillow==13.0.0", "fixture>=1"]
[tool.uv]
override-dependencies = ["Pillow==13.0.0", "Py_NaCl>=1.6", "spacy-curated-transformers; sys_platform == 'never'"]
TOML
cat > "$source_root/uv.lock" <<'LOCK'
version = 1
[[package]]
name = "pillow"
version = "13.0.0"
[[package]]
name = "py-nacl"
version = "1.6.0"
LOCK
git() {
  case "$*" in
    *'rev-parse HEAD'*) printf '%s\\n' "$hermes_commit" ;;
    *'diff --quiet'*) return "\${DIRTY:-0}" ;;
    *) echo forbidden_git >&2; return 97 ;;
  esac
}
python3() {
  # A regression to the old pip resolver must fail without executing an install.
  if [[ "$1" == -m ]]; then echo forbidden_python_install >&2; return 97; fi
  command python3 "$@"
}
uv() {
  printf '%s\\n' "$*" >> "$TEST_ROOT/uv-commands"
  case "$*" in
    'export --frozen --no-dev --no-hashes --no-emit-project --project '*)
      [[ "$6" == --project && "$7" == "$source_root" ]]
      [[ -f "$source_root/uv.lock" ]]
      if [[ "\${CHANGE_LOCK:-0}" == 1 ]]; then echo '# changed' >> "$source_root/uv.lock"; fi
      if [[ "\${EXPORT_FAIL:-0}" == 1 ]]; then return 1; fi
      echo "fixture==\${EXPORT_VERSION:-1}"
      ;;
    'venv --python python3.14 '*)
      [[ "$4" == "$venv_root" ]]
      mkdir -p "$venv_root/bin"
      cat > "$venv_root/bin/python" <<'PYTHON'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == -c ]]; then
  [[ "$*" == *'15.0.1'* && "$*" == *'6.0.3'* ]]
else
  [[ "$1" == - && "$2" == "$source_root" ]]
  [[ "$HOME" == "$HERMES_HOME" && "$PYTHONDONTWRITEBYTECODE" == 1 ]]
  contents="$(cat)"
  [[ "$contents" == *'from gateway.run import GatewayRunner'* ]]
  [[ "$contents" == *'import gateway.session_controls, gateway.run_runtime'* ]]
  echo "$3" >> "$TEST_ROOT/smokes"
  exit "\${IMPORT_FAIL:-0}"
fi
PYTHON
      chmod 700 "$venv_root/bin/python"
      export source_root
      ;;
    'pip install --no-deps --python '*)
      [[ "$5" == "$venv_root/bin/python" && "$6" == -r && "$7" == "$cache_root/requirements.txt" ]]
      echo locked >> "$TEST_ROOT/installs"
      ;;
    'pip install --python '*)
      [[ "$4" == "$venv_root/bin/python" && "$5" == websockets==15.0.1 && "$6" == PyYAML==6.0.3 ]]
      echo test-pins >> "$TEST_ROOT/installs"
      ;;
    'pip freeze --python '*) echo "fixture==\${PACKAGE_VERSION:-1}" ;;
    'pip check --python '*)
      if [[ "\${BROKEN_DEPS:-0}" == 1 ]]; then
        printf '%s\\n' "\${CHECK_REPORT:-unreadable_check_report}" >&2
        return 1
      fi
      ;;
    *) echo forbidden_uv >&2; return 97 ;;
  esac
}
`;

it('prepares each pin from its frozen lock without resolving the graph and reuses its runtime', () => {
  const result = cacheShell(cacheSetup + `
for hermes_commit in d923a5eb487a17c0a68801bba9ef0f56c81040a8 bf0203a794a07aac3ff764972ab9087baa4e4f4e; do
  stock_prepare_cache
  [[ "$(cat "$TEST_ROOT/installs")" == $'locked\\ntest-pins' ]]
  stock_prepare_cache
  [[ "$(wc -l < "$TEST_ROOT/installs")" == 2 ]]
  rm "$TEST_ROOT/installs"
done
[[ "$(cat "$TEST_ROOT/smokes")" == $'0\\n0\\n1\\n1' ]]
`);
  expect(result.status, result.stderr).toBe(0);
});

it.each(['source', 'packages', 'dependencies'])('refuses changed cached %s', mode => {
  const mutation = mode === 'source' ? 'export DIRTY=1' : mode === 'packages' ? 'export PACKAGE_VERSION=2' : 'export BROKEN_DEPS=1';
  const result = cacheShell(cacheSetup + `
stock_prepare_cache
${mutation}
stock_prepare_cache
`);
  expect(result.status).toBe(1);
  expect(result.stderr).toContain(mode === 'source' ? 'pinned source is missing or changed' : 'cached Python dependencies changed');
});

it('includes the export hash in the input stamp and rebuilds when the exported graph changes', () => {
  const result = cacheShell(cacheSetup + `
stock_prepare_cache
first="$(cat "$venv_root/.inputs")"
export EXPORT_VERSION=2
stock_prepare_cache
[[ "$first" != "$(cat "$venv_root/.inputs")" ]]
[[ "$(wc -l < "$TEST_ROOT/installs")" == 4 ]]
[[ "$(cat "$venv_root/.inputs")" == *"requirements=$(sha256sum "$cache_root/requirements.txt" | cut -d' ' -f1)" ]]
`);
  expect(result.status, result.stderr).toBe(0);
});

it.each([
  ['missing uv', 'unset -f uv; command() { [[ "$*" != "-v uv" ]] && builtin command "$@"; }', 'requires uv on PATH'],
  ['missing lock', 'rm "$source_root/uv.lock"', 'pinned uv.lock is absent'],
  ['changed lock', 'export CHANGE_LOCK=1', 'pinned uv.lock changed during export'],
  ['failed export', 'export EXPORT_FAIL=1', 'frozen uv.lock export failed'],
  ['failed import', 'export IMPORT_FAIL=1', 'gateway import smoke failed'],
])('refuses %s without stamping a successful preparation', (_label, mutation, diagnostic) => {
  const result = cacheShell(cacheSetup + `
${mutation}
set +e
(set -e; stock_prepare_cache)
status=$?
[[ "$status" != 0 && ! -e "$venv_root/.inputs" ]]
`);
  expect(result.status, result.stderr).toBe(0);
  expect(result.stderr).toContain(diagnostic);
});

const pillowMismatch = 'The package `browser-harness` requires `pillow==12.3.0`, but `13.0.0` is installed';
const overrideReport = 'Using Python 3.14.4 environment at: fixture\nChecked 68 packages in 1ms\nFound 1 incompatibility\n' + pillowMismatch;

it.each([
  ['the declared locked override', overrideReport, true],
  ['normalized override names', 'Found 1 incompatibility\nThe package `discord` requires `py.nacl<1.6`, but `1.6.0` is installed', true],
  ['an undeclared package', overrideReport.replaceAll('pillow', 'fixture'), false],
  ['an unlocked version', overrideReport.replace('`13.0.0`', '`99.0.0`'), false],
  ['a missing dependency', 'Found 1 incompatibility\nThe package `browser-harness` requires `pillow==12.3.0`, but it is not installed', false],
  ['a truncated report', overrideReport.replace('Found 1 incompatibility\n', ''), false],
  ['a wrong diagnostic count', overrideReport.replace('Found 1', 'Found 2'), false],
  ['an unknown diagnostic', overrideReport + '\nerror: unreadable metadata', false],
  ['an additional unrelated mismatch', 'Found 2 incompatibilities\n' + pillowMismatch + '\nThe package `fixture` requires `other==1`, but `2` is installed', false],
])('checks %s against TOML overrides and locked versions', (_label, report, accepts) => {
  const result = cacheShell(cacheSetup + `
export BROKEN_DEPS=1
stock_check_dependencies /fixture/python
`, { CHECK_REPORT: report });
  expect(result.status, result.stderr).toBe(accepts ? 0 : 1);
  expect(result.stderr).toContain(accepts ? 'accepted only pinned override mismatches' : report.split('\n').at(-1)!);
});

it('uses the pinned stock checker when present without loading the PM facade', () => {
  const result = cacheShell(cacheSetup + `
mkdir "$source_root/pm"
echo 'raise RuntimeError("facade_import_forbidden")' > "$source_root/pm/__init__.py"
cat > "$source_root/pm/pip_check.py" <<'CHECKER'
def unexpected_incompatibilities(report, lock):
    assert lock.name == "uv.lock"
    raise RuntimeError("stock_checker_called")
CHECKER
export BROKEN_DEPS=1
stock_check_dependencies /fixture/python
`, { CHECK_REPORT: overrideReport });
  expect(result.status).toBe(1);
  expect(result.stderr).toContain('stock_checker_called');
  expect(result.stderr).not.toContain('facade_import_forbidden');
});

describe("stock mutation settlement ownership", () => {
  const inventory = fileURLToPath(new URL("./stock_mutation_inventory.py", import.meta.url));

  it("requires an explicit strategy at every Python mutation call site", () => {
    const result = spawnSync("python3", [inventory, stockPython], {
      encoding: "utf8", env: { ...process.env, PYTHONDONTWRITEBYTECODE: "1" },
    });
    expect(result.status, result.stdout + result.stderr).toBe(0);
    const report = JSON.parse(result.stdout);
    expect(report.sites.length).toBeGreaterThanOrEqual(38);
    expect(report.missing).toEqual([]);
  });

  it("rejects nested/raw mutation sites and explicit None without trusting comments", () => {
    const result = spawnSync("python3", ["-c", `
import sys
sys.path.insert(0, sys.argv[1])
from stock_mutation_inventory import inventory
rows = inventory('''
# reconcile=pretend()
asyncio.to_thread(request_json, base, route, method="POST", payload={})
urllib.request.Request(route, method="DELETE", reconcile=None)
request_json(base, route, method="PATCH", reconcile=stock_mutation_receipt("PATCH"))
request_json(base, route, method="PUT", reconcile=stock_mutation_receipt("GET"))
request_json(base, route, method="POST", reconcile=arbitrary_variable)
request_json(base, route, method="POST", reconcile=unknown_factory())
''')
assert [row["declared"] for row in rows] == [False, False, True, False, False, False]
print("stock_mutation_inventory_negative_cases_ok")
`, fileURLToPath(new URL(".", import.meta.url))], {
      encoding: "utf8", env: { ...process.env, PYTHONDONTWRITEBYTECODE: "1" },
    });
    expect(result.status, result.stderr).toBe(0);
  });
});

it("runs the Python transport fault and unknown-outcome contracts", () => {
  const result = spawnSync("python3", ["-B", fileURLToPath(new URL("./stock_mutation_contract.py", import.meta.url)), "-v"], {
    encoding: "utf8", timeout: 10_000, env: { ...process.env, PYTHONDONTWRITEBYTECODE: "1" },
  });
  expect(result.status, result.stdout + result.stderr).toBe(0);
});

it("prepares the cache for the gate's upstream-only stock environment", () => {
  const result = cacheShell(cacheSetup + `
export HERMES_STOCK_CACHE_ROOT="$cache_root"
export UNBOUND_TEST_HERMES_UPSTREAM="$cache_root/source"
[[ -z "\${UNBOUND_TEST_HERMES_PYTHON+x}" ]]
stock_prepare_cache
[[ "$source_root" == "$HERMES_STOCK_CACHE_ROOT/source" ]]
[[ "\${python_command[*]}" == "$HERMES_STOCK_CACHE_ROOT/venv/bin/python" ]]
[[ -f "$venv_root/.inputs" ]]
[[ "$(cat "$TEST_ROOT/installs")" == $'locked\\ntest-pins' ]]
[[ "$(cat "$TEST_ROOT/smokes")" == 0 ]]
`);
  expect(result.status, result.stderr).toBe(0);
});

it("uses supplied immutable stock inputs without preparing or writing a cache", () => {
  const result = cacheShell(`
mkdir -p "$TEST_ROOT/supplied-source"
export UNBOUND_TEST_HERMES_PYTHON=/usr/bin/true
export UNBOUND_TEST_HERMES_UPSTREAM="$TEST_ROOT/supplied-source"
stock_prepare_cache
[[ "$source_root" == "$TEST_ROOT/supplied-source" ]]
[[ "\${python_command[*]}" == /usr/bin/true ]]
[[ ! -e "$cache_root" ]]
`);
  expect(result.status, result.stderr).toBe(0);
});

it.each(["python-only", "relative", "missing-python", "relative-source", "missing-source"])("refuses %s supplied stock inputs", mode => {
  const result = cacheShell(`
export UNBOUND_TEST_HERMES_PYTHON='${mode === "relative" ? "relative" : mode === "missing-python" ? "/missing-stock-python" : "/usr/bin/true"}'
${mode === "python-only" ? "unset UNBOUND_TEST_HERMES_UPSTREAM" : `export UNBOUND_TEST_HERMES_UPSTREAM='${mode === "relative-source" ? "relative" : mode === "missing-source" ? "/missing-stock-source" : "/usr/bin"}'`}
stock_prepare_cache
`);
  expect(result.status).toBe(1);
  expect(result.stderr).toContain("absolute existing inputs required");
});
