# SPDX-License-Identifier: MIT
"""Offline stock split/snapshot contracts: no SDK, git, installs or relay."""
import ast
import asyncio
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import uuid
from unittest.mock import AsyncMock, patch

ROOT = Path(__file__).parent


def load(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / (name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


snapshot = load('stock-snapshot')
cohorts = load('stock-cohorts')


class CohortContracts(unittest.TestCase):
    def test_exact_union_rejects_omission_duplicate_unknown(self):
        cohorts.validate_selectors(cohorts.COHORTS)
        for invalid in (cohorts.COHORTS[:-1], (*cohorts.COHORTS, 'rich'), (*cohorts.COHORTS, 'unknown')):
            with self.assertRaisesRegex(ValueError, 'union_incomplete'):
                cohorts.validate_selectors(invalid)

    def test_preserves_every_original_assertion_and_detects_dropped_check(self):
        source = (ROOT / 'stock-hermes-v2026.8.31.py').read_text()
        baseline = json.loads((ROOT / 'stock-proof-assertions.json').read_text())
        cohorts.verify_proof(source, baseline)
        self.assertEqual(sum(baseline.values()), 372)
        with self.assertRaisesRegex(ValueError, 'assertion_inventory_changed'):
            cohorts.verify_proof(source.replace('assert result.success', 'pass # removed', 1), baseline)
        changed = source.replace('assert result.success', 'assert not result.success', 1)
        self.assertEqual(sum(cohorts.assertion_inventory(changed).values()), 372)
        with self.assertRaisesRegex(ValueError, 'assertion_inventory_changed'):
            cohorts.verify_proof(changed, baseline)

    def test_inventory_is_independent_of_ast_dump_format(self):
        source = 'assert len(value) == 9000'
        expected = cohorts.assertion_inventory(source)
        # Python 3.12 includes empty fields; 3.14 omits them by default.
        # Neither presentation format is an assertion identity.
        with patch.object(ast, 'dump', return_value='different interpreter dump'):
            self.assertEqual(cohorts.assertion_inventory(source), expected)

    def test_inventory_preserves_meaning_and_multiplicity_ignoring_formatting(self):
        source = 'assert f(value) == 1, "failed"\n'
        expected = cohorts.assertion_inventory(source)
        self.assertEqual(cohorts.assertion_inventory(
            '# comment\nassert (f( value ) == 1), "failed"  # comment\n'), expected)
        self.assertEqual(cohorts.assertion_inventory(source * 2),
                         {identity: count * 2 for identity, count in expected.items()})
        for changed in ('assert f(value) != 1, "failed"',
                        'assert f(other) == 1, "failed"',
                        'assert f(value) == 2, "failed"',
                        'assert f(value) == 1, "other"',
                        'assert f(value) == 1'):
            with self.subTest(changed=changed):
                self.assertNotEqual(cohorts.assertion_inventory(changed), expected)

    def test_server_owns_port_zero_and_publishes_endpoint(self):
        command = '''set -euo pipefail
source "$1"
stock_choose_port
[[ "$relay_port" == 0 && -z "$base_url" ]]
relay_log="$2/relay.log"
printf '[wrangler:info] Ready on http://127.0.0.1:34567\\n' > "$relay_log"
[[ "$(stock_read_endpoint)" == http://127.0.0.1:34567 ]]
printf 'Ready on http://127.0.0.1:0\\n' > "$relay_log"
if stock_read_endpoint; then exit 91; fi
'''
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(['bash', '-c', command, 'contract', str(ROOT / 'run-stock-hermes.sh'), tmp], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_actual_cohort_dispatch_bootstraps_private_ids_and_closes_transport(self):
        # Execute the actual extracted bootstrap/dispatch AST with transport
        # boundaries replaced; this catches missing state and wrong dispatch.
        tree = ast.parse((ROOT / 'stock-hermes-v2026.8.31.py').read_text())
        run = next(n for n in tree.body if isinstance(n, ast.AsyncFunctionDef) and n.name == 'run')
        start = next(i for i, n in enumerate(run.body) if isinstance(n, ast.Assign)
                     and any(isinstance(t, ast.Name) and t.id == 'seed' for t in n.targets))
        end = next(i for i, n in enumerate(run.body) if isinstance(n, ast.Assign)
                   and any(isinstance(t, ast.Name) and t.id == 'first_arrived' for t in n.targets))
        selected = ast.parse('async def selected(base_url, source, cohort): pass').body[0]
        selected.body = run.body[start:end]
        module = ast.fix_missing_locations(ast.Module(body=[selected], type_ignores=[]))
        observed = []
        closed = []
        def request(_base, path, **kwargs):
            if path == '/__stock/seed':
                return {'gatewayId': 'gw-' + str(uuid.uuid4()), 'enrollmentToken': 'synthetic'}
            if path == '/__stock/channel':
                return {'channelId': str(uuid.uuid4())}
            raise AssertionError('unexpected_bootstrap_request')
        def result(_base, path, **kwargs):
            method = kwargs['method']
            if path == '/__stock/profile':
                return 200, kwargs['payload']
            return (204, {}) if method == 'DELETE' else (201, {})
        def enroll(**kwargs):
            return {'gatewayId': kwargs['gateway_id'], 'secret': 'synthetic'}
        class Transport:
            def __init__(self, *_args, **kwargs):
                self.id = kwargs['gateway_id']
                observed.append(self.id)
            async def connect(self): return True
            async def handshake(self): return 'descriptor'
            async def disconnect(self): closed.append(self.id)
        async def cleanup(error, actions):
            for _, action in actions:
                await action()
            if error is not None:
                raise error
        linked, public = AsyncMock(return_value={}), AsyncMock(return_value={})
        namespace = dict(asyncio=asyncio, uuid=uuid, request_json=request,
                         request_json_result=result, _post_enroll=enroll,
                         stock_mutation_receipt=lambda *_a, **_k: None,
                         reconcile_device_registration=lambda *_a, **_k: None,
                         STOCK_BEARER='synthetic', GATEWAY_PREFIX='gw-',
                         ForwardingResultRecorder=Transport, prove_linked_controls=linked,
                         prove_public_handoff=public, finish_owned_cleanup=cleanup,
                         verify_stock_checkout=lambda _: None,
                         stock_cohort_complete=lambda *_: None)
        exec(compile(module, 'actual_stock_bootstrap', 'exec'), namespace)
        for cohort in ('linked', 'public'):
            asyncio.run(namespace['selected']('http://synthetic.invalid', ROOT, cohort))
        self.assertEqual(len(set(observed)), 2)
        self.assertEqual(observed, closed)
        linked.assert_awaited_once()
        public.assert_awaited_once_with('descriptor')
        self.assertEqual(len(set(linked.await_args.args[1])), 3)

    def test_capacity_refusal_waits_for_restore_before_real_caller_retries(self):
        tree = ast.parse((ROOT / 'stock-hermes-v2026.8.31.py').read_text())
        recorder = next(n for n in ast.walk(tree)
                        if isinstance(n, ast.ClassDef) and n.name == 'ForwardingResultRecorder')
        send = next(n for n in recorder.body
                    if isinstance(n, ast.AsyncFunctionDef) and n.name == 'send_outbound')
        selected = ast.ClassDef(name='Recorder', bases=[ast.Name(id='Base', ctx=ast.Load())],
                                keywords=[], body=[send], decorator_list=[])
        module = ast.fix_missing_locations(ast.Module(body=[selected], type_ignores=[]))
        refusal = {'success': False, 'code': 'capacity_unavailable'}
        class Base:
            async def send_outbound(self, action, *, platform=None):
                return refusal
        namespace = dict(Base=Base, Any=object, asyncio=asyncio)
        exec(compile(module, 'actual_stock_send_outbound', 'exec'), namespace)
        async def exercise():
            transport = namespace['Recorder']()
            transport.final_trace = None
            transport.results = []
            transport.capacity_retry_release = asyncio.Event()
            task = asyncio.create_task(transport.send_outbound({'content': 'synthetic'}))
            try:
                await asyncio.sleep(0)
                self.assertEqual(transport.results, [({'content': 'synthetic'}, refusal)])
                self.assertFalse(task.done(), 'caller must wait until capacity is restored')
                transport.capacity_retry_release.set()
                self.assertIs(await task, refusal)
                transport.capacity_retry_release = None
                self.assertIs(await transport.send_outbound({}), refusal)
            finally:
                transport.capacity_retry_release = None
                if not task.done():
                    task.cancel()
                await asyncio.gather(task, return_exceptions=True)
        asyncio.run(exercise())

    def test_publication_refuses_untracked_source_before_copy(self):
        command = '''set -euo pipefail
source "$1"
cache_root="$2/cache"
source_root="$cache_root/source"
git() { printf '?? untracked-synthetic.py\\n'; }
stock_use_snapshot
'''
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(['bash', '-c', command, 'contract', str(ROOT / 'run-stock-hermes.sh'), tmp],
                                    env={**os.environ, 'UNBOUND_STOCK_CACHE_READ_ONLY': '0',
                                         'HERMES_STOCK_LOCAL_CHECKOUT': '', 'UNBOUND_TEST_HERMES_PYTHON': ''},
                                    capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stderr, 'Stock publication refused: source has local changes.\n')

    def test_import_smoke_never_writes_beside_read_only_cache(self):
        command = '''set -euo pipefail
source "$1"
cache_root="$2/cache"
run_root="$2/run"
source_root="$cache_root/source"
hermes_commit=synthetic
mkdir -p "$source_root" "$run_root"
chmod 500 "$cache_root"
stock_import_smoke /usr/bin/true
[[ -z "$(ls -A "$run_root")" ]]
[[ "$(ls -A "$cache_root")" == source ]]
chmod 700 "$cache_root"
'''
        with tempfile.TemporaryDirectory() as tmp:
            try:
                result = subprocess.run(['bash', '-c', command, 'contract', str(ROOT / 'run-stock-hermes.sh'), tmp], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
            finally:
                cache = Path(tmp) / 'cache'
                if cache.exists():
                    cache.chmod(0o700)


class SnapshotContracts(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.cache = Path(self.temporary.name)
        (self.cache / 'source').mkdir()
        (self.cache / 'source/uv.lock').write_text('verified pinned lock')
        (self.cache / 'venv/bin').mkdir(parents=True)
        (self.cache / 'venv/bin/python').write_text('verified interpreter')
        (self.cache / 'venv/.inputs').write_text('verified inputs')
        # uv/Python environments can include an internal lib64 directory link.
        (self.cache / 'venv/lib').mkdir()
        (self.cache / 'venv/lib64').symlink_to('lib', target_is_directory=True)
        self.pin = 'a' * 40

    def tearDown(self):
        # The test owns these otherwise immutable fixtures.
        for root, dirs, files in os.walk(self.cache):
            Path(root).chmod(0o700)
            for name in files:
                path = Path(root) / name
                if not path.is_symlink():
                    path.chmod(0o600)
        self.temporary.cleanup()

    def test_publication_seals_copy_and_concurrent_readers_leave_it_unchanged(self):
        root = snapshot.publish(self.cache, self.pin)
        before = snapshot.inventory(root)
        with ThreadPoolExecutor(max_workers=4) as pool:
            self.assertEqual(list(pool.map(lambda _: snapshot.verify(root, self.pin), range(8))), [root] * 8)
        self.assertEqual(before, snapshot.inventory(root))
        self.assertEqual(snapshot.publish(self.cache, self.pin), root)
        (self.cache / 'source/uv.lock').write_text('mutable staging changes')
        self.assertEqual(snapshot.verify(root, self.pin), root)
        (self.cache / 'venv/.inputs').write_text('different verified runtime')
        other = snapshot.publish(self.cache, self.pin)
        self.assertNotEqual(root, other)
        self.assertEqual(snapshot.verify(root, self.pin), root)

    def test_corruption_wrong_pin_and_writable_snapshot_fail_closed(self):
        root = snapshot.publish(self.cache, self.pin)
        with self.assertRaisesRegex(ValueError, 'integrity_failed'):
            snapshot.verify(root, 'b' * 40)
        file = root / 'source/uv.lock'
        file.chmod(file.stat().st_mode | 0o200)
        with self.assertRaisesRegex(ValueError, 'writable'):
            snapshot.verify(root, self.pin)
        file.write_text('corrupt')
        file.chmod(0o444)
        with self.assertRaisesRegex(ValueError, 'integrity_failed'):
            snapshot.verify(root, self.pin)
        with self.assertRaisesRegex(ValueError, 'integrity_failed'):
            snapshot.publish(self.cache, self.pin)


if __name__ == '__main__':
    unittest.main()
