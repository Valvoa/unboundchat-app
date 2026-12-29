// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { runtimeStateWriter } from "./runtime-state";

test("child runtime state stays readable at the writer's truncation boundary", async () => {
  const root = mkdtempSync(join(tmpdir(), "connector-runtime-state-"));
  try {
    const source = `import json, os
from pathlib import Path
${runtimeStateWriter}
path = Path(${JSON.stringify(join(root, "restart.json"))})
path.write_text(json.dumps({'pid': 101, 'gateway_state': 'running'}))
original = Path.write_text
observed = []
def interrupted_write(target, text, *args, **kwargs):
    with target.open('w') as stream:
        stream.flush()
        # Force the same read the readiness helper performs while the child
        # has opened its output but has not written JSON yet.
        observed.append(json.loads(path.read_text())['pid'])
        stream.write(text)
Path.write_text = interrupted_write
write_runtime_state(path, {'pid': 202, 'gateway_state': 'running'})
assert observed == [101]
assert json.loads(path.read_text())['pid'] == 202
`;
    const child = Bun.spawn(["/usr/bin/python3", "-c", source], { stdout: "pipe", stderr: "pipe" });
    const [code, stdout, stderr] = await Promise.all([child.exited, new Response(child.stdout).text(), new Response(child.stderr).text()]);
    expect({ code, stdout, stderr }).toEqual({ code: 0, stdout: "", stderr: "" });
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("readiness time advances after child-start publication and never rolls back", async () => {
  const root = mkdtempSync(join(tmpdir(), "connector-readiness-clock-"));
  try {
    const source = readFileSync(new URL("../fixtures/fake-hermes-api.py", import.meta.url), "utf8") + `
assert time.monotonic() == 0.0
state = Path(os.environ['HERMES_HOME']) / 'restart.json'
state.write_text(json.dumps({'pid': 101, 'gateway_state': 'starting'}))
assert time.monotonic() == 1.0
state.write_text(json.dumps({'pid': 101, 'gateway_state': 'running'}))
assert time.monotonic() == 1.0
`;
    const child = Bun.spawn(["/usr/bin/python3", "-c", source], { env: { HERMES_HOME: root }, stdout: "pipe", stderr: "pipe" });
    const [code, stdout, stderr] = await Promise.all([child.exited, new Response(child.stdout).text(), new Response(child.stderr).text()]);
    expect({ code, stdout, stderr }).toEqual({ code: 0, stdout: "", stderr: "" });
  } finally { rmSync(root, { recursive: true, force: true }); }
});
