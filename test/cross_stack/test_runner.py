# SPDX-License-Identifier: MIT
import importlib.util
from pathlib import Path
import os
import shutil
import tempfile
import unittest
import time
from unittest.mock import patch
import machine_guard

spec = importlib.util.spec_from_file_location("cross_stack_runner", Path(__file__).with_name("run.py"))
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


class RunnerTests(unittest.TestCase):
    def setUp(self):
        parent = runner.REPO / "build/cross-stack"
        parent.mkdir(parents=True, exist_ok=True)
        self.root = Path(tempfile.mkdtemp(prefix="unit-", dir=parent))
        self.world = runner.World.__new__(runner.World)
        self.world.root = self.root
        self.world.children = {}
        self.world.logs = []
        self.world.env = {"PATH": os.environ["PATH"]}

    def tearDown(self):
        self.world.close()
        shutil.rmtree(self.root)

    def test_world_forwards_only_measurement_marker_beyond_existing_allowlist(self):
        with patch.dict(os.environ, {'PERF_TREND_RUN': 'measurement-test',
                                    'UNRELATED_PRIVATE_VALUE': 'must-not-forward'}):
            world = runner.World(parent=self.root)
        try:
            self.assertEqual(world.env['PERF_TREND_RUN'], 'measurement-test')
            self.assertNotIn('UNRELATED_PRIVATE_VALUE', world.env)
            world.start('marker', ['python3', '-c',
                "import os; print(os.environ['PERF_TREND_RUN'])"])
            self.assertEqual(world.children['marker'].wait(timeout=3), 0)
            self.assertEqual((world.root / 'marker.log').read_text().strip(),
                             'measurement-test')
        finally:
            world.close()

    def test_cleanup_reaps_only_the_recorded_child(self):
        self.world.start("owned", ["python3", "-c", "import time; time.sleep(120)"])
        child = self.world.children["owned"]
        self.world.stop("unknown")
        self.assertIsNone(child.poll())
        self.world.close()
        self.assertIsNotNone(child.poll())
        self.assertEqual(self.world.children, {})

    def test_cleanup_stops_the_owned_grandchild_too(self):
        child_id = self.root / "grandchild.pid"
        script = "import subprocess,time,pathlib,sys; child=subprocess.Popen(['python3','-c','import time; time.sleep(120)']); pathlib.Path(sys.argv[1]).write_text(str(child.pid)); time.sleep(120)"
        self.world.start("owned", ["python3", "-c", script, str(child_id)])
        end = time.monotonic() + 3
        while not child_id.exists() and time.monotonic() < end:
            time.sleep(.01)
        self.assertTrue(child_id.exists())
        pid = int(child_id.read_text())
        self.world.close()
        process = Path(f"/proc/{pid}/stat")
        def running():
            try:
                return process.read_text().split()[2] != "Z"
            except (FileNotFoundError, ProcessLookupError):
                return False  # The kernel already reaped this owned process.
        while running() and time.monotonic() < end:
            time.sleep(.01)
        self.assertFalse(running())

    def test_privacy_scan_includes_wal_and_logs_but_not_private_endpoint(self):
        hosted = self.root / "relay-state"
        hosted.mkdir()
        private = self.root / "connector"
        private.mkdir()
        (private / "private.sqlite").write_bytes(b"cross-stack-private")
        self.world.inspect_privacy()
        (hosted / "database.sqlite-wal").write_bytes(b"cross-stack-private")
        with self.assertRaisesRegex(RuntimeError, "hosted_plaintext_canary_leaked"):
            self.world.inspect_privacy()
        (hosted / "database.sqlite-wal").unlink()
        (self.root / "relay.log").write_bytes(b"cross-stack-private")
        with self.assertRaisesRegex(RuntimeError, "hosted_plaintext_canary_leaked"):
            self.world.inspect_privacy()

    def test_privacy_scan_checks_each_private_invitation_secret(self):
        import json
        (self.root / 'relay-state').mkdir()
        for index in range(2):
            (self.root / f'qr-private-{index}.json').write_text(json.dumps({'secret': str(index + 1) * 64}))
        self.world.inspect_privacy()
        (self.root / 'relay.log').write_text('2' * 64)
        with self.assertRaisesRegex(RuntimeError, 'hosted_plaintext_canary_leaked'):
            self.world.inspect_privacy()

    def test_guard_delegates_to_shared_admission(self):
        with patch.object(machine_guard._admission, "acquire") as acquire:
            runner.machine_guard()
            acquire.assert_called_once_with('shared')

    def test_missing_gateway_inputs_cannot_become_a_green_qualification(self):
        self.assertEqual(runner.verdict(True, ["requests"])[0], 2)
        self.assertIn("BLOCKED", runner.verdict(True, ["requests"])[1])
        self.assertEqual(runner.verdict(False, ["requests"])[0], 1)
        self.assertEqual(runner.verdict(True, [])[0], 0)

    def test_report_keeps_blocked_gateway_separate_from_passed_local_cases(self):
        report = self.root / "result.json"
        runner.write_report(report, True, ["requests"], False)
        import json
        saved = json.loads(report.read_text())
        self.assertEqual(saved["status"], "BLOCKED")
        self.assertEqual(saved["transport"], "passed")
        self.assertEqual(saved["fullGateway"], "blocked")
        self.assertEqual(len(saved["cases"]), 19)
        runner.write_report(report, False, [], False)
        saved = json.loads(report.read_text())
        self.assertIsNone(saved["acceptedActions"])
        self.assertTrue(all(case["status"] == "unknown" for case in saved["cases"]))

    def test_app_cases_are_reported_only_after_the_whole_runtime_passes(self):
        import json
        from runtime import APP_IDS
        report = self.root / "result.json"
        runner.write_report(report, False, [], False, base_ran=False)
        self.assertEqual(json.loads(report.read_text())["cases"], [])
        cases = [{"id": case, "status": "passed"} for case in APP_IDS]
        runner.write_report(report, True, [], False, base_ran=False, app_cases=cases)
        saved = json.loads(report.read_text())
        self.assertEqual(saved["cases"], cases)
        self.assertTrue(saved["fullyQualified"])

    def test_runtime_filter_does_not_launch_the_protocol_fault_matrix(self):
        from faults.suite import select_cases
        self.assertEqual(select_cases("APP_TEXT"), [])


if __name__ == "__main__":
    unittest.main()
