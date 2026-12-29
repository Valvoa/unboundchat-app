// SPDX-License-Identifier: MIT
import { spawn } from "node:child_process";
import { mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it, vi } from "vitest";

// Exercise the real admission process and pipe handoff on portable disk-backed
// test roots. Only the mount-kind probe is synthetic; production still refuses
// disk storage when RAM scratch was explicitly requested.
vi.mock("node:fs/promises", async importOriginal => {
  const actual = await importOriginal<typeof import("node:fs/promises")>();
  return { ...actual, statfs: async (path: string) => ({
    ...await actual.statfs(path, { bigint: true }), type: 0x01021994n,
  }) };
});

import { RelayTestTemporaryError, relayScratchStdio, relayTestRunnerFailure, withRelayTestTemporaryStorage } from "../tool/run-tests";

describe("relay runner failure diagnostics", () => {
  it("reports fixed error classes and codes without arbitrary content", () => {
    const sentinel = "/private/user-content-sentinel";
    const system = Object.assign(new Error(sentinel), { code: "ENOENT", path: sentinel });
    expect(relayTestRunnerFailure(system)).toBe("test_runner_failed error_class=Error code=ENOENT");
    expect(relayTestRunnerFailure(new RelayTestTemporaryError("relay_test_tmp_pipe_failed")))
      .toBe("test_runner_failed error_class=RelayTestTemporaryError code=relay_test_tmp_pipe_failed");
    const custom = Object.assign(new TypeError(sentinel), { name: sentinel, code: sentinel });
    expect(relayTestRunnerFailure(custom)).toBe("test_runner_failed error_class=TypeError code=unknown");
    expect(relayTestRunnerFailure(new RelayTestTemporaryError(sentinel)))
      .toBe("test_runner_failed error_class=RelayTestTemporaryError code=unknown");
    expect(relayTestRunnerFailure(new AggregateError([system], sentinel)))
      .toBe("test_runner_failed error_class=AggregateError code=unknown");
    expect(relayTestRunnerFailure({ name: sentinel, code: sentinel }))
      .toBe("test_runner_failed error_class=UnknownThrownValue code=unknown");
  });
});

describe.runIf(process.platform === "linux")("aggregate relay scratch adapter", () => {
  it("prints only the safe reason from the real CLI catch", async () => {
    const base = await mkdtemp(join(tmpdir(), "relay-runner-failure-"));
    try {
      let stderr = "";
      const result = await new Promise<number | null>((done, reject) => {
        const child = spawn("bun", [fileURLToPath(new URL("../tool/run-tests.ts", import.meta.url)), "test/push-delivery.test.ts"], {
          env: { ...process.env, UNBOUND_RELAY_TEST_TMP_BASE: join(base, "private-content-sentinel") },
          stdio: ["ignore", "ignore", "pipe"],
        });
        child.stderr!.on("data", chunk => { stderr += chunk; });
        child.on("error", reject);
        child.on("close", done);
      });
      expect(result).toBe(1);
      expect(stderr).toBe("test_runner_failed error_class=Error code=ENOENT\n");
    } finally { await rm(base, { recursive: true, force: true }); }
  });

  it("inherits admission descriptors when the runner uses Bun", async () => {
    const base = await mkdtemp(join(tmpdir(), "relay-admission-bun-"));
    try {
      const program = `
        import { mock } from "bun:test";
        import { spawn } from "node:child_process";
        const actual = await import("node:fs/promises");
        const realStatfs = actual.statfs;
        mock.module("node:fs/promises", () => ({ ...actual,
          statfs: async path => ({ ...await realStatfs(path, { bigint: true }), type: 0x01021994n }),
        }));
        const { withRelayTestTemporaryStorage, relayScratchStdio } = await import(${JSON.stringify(fileURLToPath(new URL("../tool/run-tests.ts", import.meta.url)))});
        await withRelayTestTemporaryStorage(async selected => {
          await new Promise((done, reject) => {
            const child = spawn("node", ["-e", "require('node:fs').fstatSync(3)"], {
              stdio: ["ignore", "pipe", "pipe", ...relayScratchStdio(selected)],
            });
            child.on("error", reject);
            child.on("close", code => code === 0 ? done() : reject(Error("descriptor_not_inherited")));
          });
        }, { ...process.env, UNBOUND_RELAY_TEST_TMP_BASE: process.argv[1] });
      `;
      const result = await new Promise<number | null>((done, reject) => {
        const child = spawn("bun", ["-e", program, base], {
          stdio: "ignore",
        });
        child.on("error", reject);
        child.on("close", done);
      });
      expect(result).toBe(0);
    } finally { await rm(base, { recursive: true, force: true }); }
  });

  it("hands the reservation pipe to original children and joins before cleanup", async () => {
    const base = await mkdtemp(join(tmpdir(), "relay-admission-adapter-"));
    let owned = "";
    const environment = { ...process.env, UNBOUND_RELAY_TEST_TMP_BASE: base };
    try {
      expect(relayScratchStdio(environment)).toEqual([]);
      expect(await withRelayTestTemporaryStorage(async selected => {
        owned = selected.TMPDIR!;
        expect(relayScratchStdio(selected)).toHaveLength(1);
        await writeFile(join(owned, "marker"), "joined");
        await new Promise<void>((done, reject) => {
          const child = spawn(process.execPath, ["-e", "require('node:fs').fstatSync(3)"], {
            stdio: ["ignore", "pipe", "pipe", ...relayScratchStdio(selected)],
          });
          child.on("error", reject);
          child.on("close", code => code === 0 ? done() : reject(Error("scratch_pipe_not_inherited")));
        });
        expect(await readFile(join(owned, "marker"), "utf8")).toBe("joined");
        return 42;
      }, environment)).toBe(42);
      await expect(stat(owned)).rejects.toMatchObject({ code: "ENOENT" });
      expect(relayScratchStdio(environment)).toEqual([]);
    } finally { await rm(base, { recursive: true, force: true }); }
  });

  it("joins concurrent roots and preserves the original work failure", async () => {
    const base = await mkdtemp(join(tmpdir(), "relay-admission-overlap-"));
    const environment = { ...process.env, UNBOUND_RELAY_TEST_TMP_BASE: base };
    const primary = Error("synthetic_fixture_failed");
    const roots: string[] = [];
    let release!: () => void;
    const both = new Promise<void>(done => { release = done; });
    try {
      const results = await Promise.allSettled([false, true].map(fails =>
        withRelayTestTemporaryStorage(async selected => {
          roots.push(selected.TMPDIR!);
          if (roots.length === 2) release();
          await both;
          expect(new Set(roots).size).toBe(2);
          expect(relayScratchStdio(selected)).toHaveLength(1);
          if (fails) throw primary;
          return 7;
        }, environment)));
      expect(results).toEqual([
        { status: "fulfilled", value: 7 }, { status: "rejected", reason: primary },
      ]);
      for (const root of roots) await expect(stat(root)).rejects.toMatchObject({ code: "ENOENT" });
    } finally { await rm(base, { recursive: true, force: true }); }
  });
});
