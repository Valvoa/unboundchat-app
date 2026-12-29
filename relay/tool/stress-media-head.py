# SPDX-License-Identifier: MIT
"""Repeat the HEAD admission regression with at most 14 Node busy loops.

Usage: python3 relay/tool/stress-media-head.py before|after|both
The generated Vitest cases keep isolated storage and the original teardown.
Twenty independent repetitions per file bound each runtime's fixture population.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def run_case(label, root, children):
    relay = root / 'relay'
    output = root / 'build/flakes202'
    output.mkdir(parents=True, exist_ok=True)
    temporary = output / 'tmp'
    temporary.mkdir(exist_ok=True)
    source = (relay / 'test/media-lifecycle.test.ts').read_text()
    original = 'it("reuses an unstarted HEAD backlog after control capacity is available", async (ctx) =>'
    if source.count(original) != 1:
        raise SystemExit('head_regression_selector_changed')
    start = source.index('        while (true) {', source.index(original))
    end = source.index('        ownedOutcomes.push(Promise.allSettled([retried]));', start)
    admission = source[start:end]
    contender = """        let releaseContender = acquireMediaControl(target.gateway.access.gatewayGeneration);
        while (releaseContender === null) {
          ctx.signal.throwIfAborted();
          await new Promise<void>((resolve) => setTimeout(resolve, 0));
          releaseContender = acquireMediaControl(target.gateway.access.gatewayGeneration);
        }
        setTimeout(releaseContender, 0);
"""
    if label == 'before':
        # Reconstruct the reported fixture's missing admission check and 20ms
        # predicate. A real control contender makes the escaped order explicit.
        immediate = """        retried = Promise.resolve(instance.cancelMediaAction(
          cancelInput(unknownTarget),
        ));
"""
        source = source[:start] + contender + immediate + source[end:]
        hook = '        ctx.signal.throwIfAborted();\n        await Promise.race([\n          headStarted,'
        if source.count(hook) != 1:
            raise SystemExit('head_regression_baseline_changed')
        historical = """        const settled = await Promise.race([
          retried.then(() => true, () => true),
          new Promise<boolean>((resolve) => setTimeout(() => resolve(false), 20)),
        ]);
        if (settled) console.log(JSON.stringify({
          code: "test.headRetry.settled",
          settlement,
          headCalls: Reflect.get(instance, "testRetriedHeadCalls"),
          ...mediaLifecycleFacts(state.storage.sql),
        }));
        expect(settled).toBe(false);
"""
        source = source.replace(hook, historical + hook)
    else:
        source = source[:start] + contender + admission + source[end:]
    test_files = []
    try:
        # Each repetition is independent. File isolation retires its runtime
        # after twenty cases, rather than accumulating hundreds of DO fixtures
        # in one Worker. Every case still runs once with the normal watchdog.
        for offset in range(0, 200, 20):
            repeated = (f'it.for(Array.from({{ length: 20 }}, (_, i) => i + {offset + 1}))'
                        '("reuses an unstarted HEAD backlog after control capacity is available [%i]", async (_iteration, ctx) =>')
            with tempfile.NamedTemporaryFile(mode='w', dir=relay / 'test',
                                             prefix='media-head-stress-', suffix='.test.ts', delete=False) as stream:
                test_files.append(Path(stream.name))
                stream.write(source.replace(original, repeated))
        environment = {**os.environ, 'TMPDIR': str(temporary), 'CI': 'true',
                       'WRANGLER_SEND_METRICS': 'false'}
        report_path = output / f'relay-{label}.json'
        report_path.unlink(missing_ok=True)
        with (output / f'relay-{label}.log').open('w') as log:
            result = subprocess.run(['bunx', '--no-install', 'vitest', 'run',
                *(str(path.relative_to(relay)) for path in test_files),
                '-t', 'reuses an unstarted HEAD backlog',
                # Preserve the normal five-second watchdog. Each cohort gets
                # the same CPU load without a competing fixture universe.
                '--maxWorkers=1', '--reporter=verbose', '--reporter=json',
                '--outputFile.json=' + str(report_path)], cwd=relay, env=environment,
                stdout=log, stderr=subprocess.STDOUT)
        report = json.loads(report_path.read_text())
        passed, failed = report['numPassedTests'], report['numFailedTests']
        pending_owners = 0
        if label == 'before':
            for line in (output / f'relay-{label}.log').read_text().splitlines():
                if line.startswith('{"code":"test.headRetry.settled"'):
                    observed = json.loads(line)
                    if (observed['settlement'] == {'status': 'fulfilled', 'value': 'pending'}
                            and observed['headCalls'] == 0 and any(
                                write['write_kind'] == 'HEAD' and write['state'] == 'PREPARED'
                                and write['count'] == 1 for write in observed['writes'])):
                        pending_owners += 1
            print(f'HEAD RETRY BEFORE: {pending_owners} fulfilled pending while the HEAD was still prepared', flush=True)
        print(f'RELAY STRESS {label.upper()}: {passed} passed, {failed} failed, '
              f'200 iterations, {len(children)} busy loops; exit={result.returncode}', flush=True)
        return result.returncode, passed, failed, pending_owners
    finally:
        for test_file in test_files:
            test_file.unlink()


def main():
    label = sys.argv[1] if len(sys.argv) == 2 else ''
    if label not in {'before', 'after', 'both'}:
        raise SystemExit('usage: stress-media-head.py before|after|both')
    root = Path(__file__).resolve().parents[2]
    # Match the task's machine guard before admitting any stress or test work.
    while subprocess.run(['pgrep', '-f', 'quality_gate[.]dart (nightly|premerge|release)|tool/release[.]dart|tool/affected_checks[.]dart'],
                         stdout=subprocess.DEVNULL).returncode == 0:
        subprocess.run(['sleep', '60'], check=True)
    children = []
    try:
        for _ in range(min(14, os.cpu_count() or 1)):
            children.append(subprocess.Popen(['node', '-e', 'for(;;){}']))
        labels = ['before', 'after'] if label == 'both' else [label]
        # Compare under the same bounded load, one cohort at a time. Concurrent
        # cohorts spend the watchdog on independent enrollments and storage I/O
        # before reaching the admission predicate this proof exercises.
        results = [run_case(name, root, children) for name in labels]
        if label == 'both':
            return 0 if results == [(1, 0, 200, 200), (0, 200, 0, 0)] else 1
        code, passed, failed, _ = results[0]
        return code if passed + failed == 200 else 1
    finally:
        for child in children:
            child.terminate()
        for child in children:
            child.wait()


if __name__ == '__main__':
    sys.exit(main())
