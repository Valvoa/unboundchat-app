// SPDX-License-Identifier: MIT
import { readFileSync, writeSync } from "node:fs";
import { createConnectorCore } from "../../src/core";

const config = JSON.parse(readFileSync(process.argv[2]!, "utf8"));
const running = await createConnectorCore({ homeTarget: async () => {} }).startConnector(config);
let signalAtMs: number | undefined, signalStarted: number | undefined, stopMs: number | undefined;
// Content-free phase timings accompany the independent observer's OS-exit
// timestamp. Nothing here forces exit or skips normal connector cleanup.
process.on("exit", () => writeSync(1, JSON.stringify({ code: "hosted_shutdown_fixture_exit", signalAtMs,
  signalToExitHookMs: signalStarted === undefined ? null : performance.now() - signalStarted, stopMs }) + "\n"));
process.on("SIGTERM", () => {
  signalAtMs = Date.now(); signalStarted = performance.now();
  void running.stop().then(() => { stopMs = performance.now() - signalStarted!; process.exitCode = 0; }, () => { process.exitCode = 1; });
});
