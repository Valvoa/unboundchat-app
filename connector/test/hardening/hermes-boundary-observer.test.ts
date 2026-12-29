// SPDX-License-Identifier: MIT
import { expect } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { stockHermesTest } from "../helpers/stock-hermes";

stockHermesTest("fault observer preserves stock calls and observes worker returns without profiling unrelated work", async ({ python }) => {
  const parent = join(import.meta.dir, ".scratch"); mkdirSync(parent, { recursive: true });
  const root = mkdtempSync(join(parent, "boundary-observer-"));
  try {
    const child = Bun.spawn([python, "-B", "-c", `
import runpy, sys, threading
observe_functions = runpy.run_path(sys.argv[1])['observe_functions']
monitoring = getattr(sys, 'monitoring', None)
def target(role):
    return role + '_saved'
def unrelated():
    return 'unrelated'
for fallback in (False, True):
    if fallback:
        sys.monitoring = None
    events = []
    previous, previous_thread = sys.getprofile(), threading.getprofile()
    def observe(frame, event, value):
        assert frame.f_code is target.__code__, 'unrelated_code_observed'
        events.append((event, frame.f_locals['role'], value))
    close = observe_functions([target.__code__], observe, threads=True)
    try:
        if monitoring is not None and not fallback:
            assert sys.getprofile() is previous, 'global_profile_installed'
            assert threading.getprofile() is previous_thread, 'worker_profile_installed'
        for _ in range(10000):
            unrelated()
        assert events == [], 'unrelated_calls_observed'
        assert target('user') == 'user_saved', 'stock_result_changed'
        worker = threading.Thread(target=lambda: target('tool'))
        worker.start()
        worker.join()
        assert events == [('call', 'user', None), ('return', 'user', 'user_saved'),
                          ('call', 'tool', None), ('return', 'tool', 'tool_saved')], events
    finally:
        close()
        if fallback:
            sys.monitoring = monitoring
    assert sys.getprofile() is previous, 'profile_not_restored'
    assert threading.getprofile() is previous_thread, 'worker_profile_not_restored'
    assert target('assistant') == 'assistant_saved'
    assert len(events) == 4, 'observer_not_closed'
print('boundary_observer_ok')
`, join(import.meta.dir, "hermes-boundary-observer.fixture.py")], {
      cwd: root, stdout: "pipe", stderr: "pipe", env: { PATH: "/usr/bin:/bin", HOME: root, PYTHONDONTWRITEBYTECODE: "1" },
    });
    const stdout = new Response(child.stdout).text(), stderr = new Response(child.stderr).text();
    expect({ exit: await child.exited, stderr: await stderr }).toEqual({ exit: 0, stderr: "" });
    expect((await stdout).trim()).toBe("boundary_observer_ok");
  } finally { rmSync(root, { recursive: true, force: true }); }
}, 20000, true);
