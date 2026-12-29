// SPDX-License-Identifier: MIT
import { writeSync } from "node:fs";
import { join } from "node:path";

// Keep the exit observer off the test runner's deliberately starved event loop.
// Its timestamp follows waitpid, so it conservatively includes actual OS exit,
// signal forwarding and observer scheduling, not just the connector's JS hook.
const child = Bun.spawn([process.execPath, "--no-env-file", join(import.meta.dir, "hosted-shutdown.fixture.ts"), process.argv[2]!], {
  env: process.env, stdin: "ignore", stdout: "pipe", stderr: "inherit",
});
process.on("SIGTERM", () => child.kill("SIGTERM"));
const receipt = new Response(child.stdout).text();
const exit = await child.exited, exitedAtMs = Date.now();
writeSync(1, JSON.stringify({ ...JSON.parse(await receipt), exitedAtMs }) + "\n");
process.exitCode = exit;
