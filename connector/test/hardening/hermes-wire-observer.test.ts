// SPDX-License-Identifier: MIT
import { expect } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { stockHermesTest } from "../helpers/stock-hermes";

stockHermesTest("reply fault observer sees completed stock socket writes, not suspension or failed writes", async ({ python, upstream }) => {
  const parent = join(import.meta.dir, ".scratch"); mkdirSync(parent, { recursive: true });
  const root = mkdtempSync(join(parent, "wire-observer-"));
  try {
    const child = Bun.spawn([python, "-B", "-c", `
import asyncio, dis, runpy, sys
from types import SimpleNamespace
from gateway.relay.ws_transport import WebSocketRelayTransport
observe_wire = runpy.run_path(sys.argv[1])['observe_wire']
code = WebSocketRelayTransport._send.__code__
events = []
def observe(frame, event, value):
    assert frame.f_code is code, 'unrelated_code_observed'
    if event == 'return' and dis.opname[code.co_code[frame.f_lasti]].startswith('RETURN'):
        events.append('written')
class Socket:
    async def send(self, wire):
        await gate.wait()
        if fail:
            raise RuntimeError('synthetic_write_failed')
async def run():
    global gate, fail
    gate, fail = asyncio.Event(), False
    close = observe_wire(code, observe)
    try:
        transport = SimpleNamespace(_ws=Socket())
        task = asyncio.create_task(WebSocketRelayTransport._send(transport, {'type': 'outbound'}))
        await asyncio.sleep(0)
        assert not events, 'suspended_write_reported_complete'
        gate.set()
        await task
        assert events == ['written'], 'completed_write_missing'
        fail = True
        try:
            await WebSocketRelayTransport._send(transport, {'type': 'outbound'})
        except RuntimeError as error:
            assert str(error) == 'synthetic_write_failed'
        else:
            raise AssertionError('write_failure_missing')
        assert events == ['written'], 'failed_write_reported_complete'
    finally:
        close()
asyncio.run(run())
print('wire_observer_ok')
`, join(import.meta.dir, "hermes-wire-observer.fixture.py")], {
      cwd: root, stdout: "pipe", stderr: "pipe", env: {
        PATH: "/usr/bin:/bin", HOME: root, HERMES_HOME: root,
        PYTHONPATH: [upstream, Bun.env.UNBOUND_TEST_HERMES_SITE_PACKAGES].filter(Boolean).join(":"),
        PYTHONDONTWRITEBYTECODE: "1", HERMES_TELEMETRY_ENABLED: "false",
      },
    });
    const stdout = new Response(child.stdout).text(), stderr = new Response(child.stderr).text();
    expect({ exit: await child.exited, stderr: await stderr }).toEqual({ exit: 0, stderr: "" });
    expect((await stdout).trim()).toBe("wire_observer_ok");
  } finally { rmSync(root, { recursive: true, force: true }); }
}, 20000, true);
