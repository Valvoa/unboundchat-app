# SPDX-License-Identifier: MIT
"""Campaign evidence rules: no score inflation, silent retries or mutable corpus."""
import hashlib
import json
import signal
import os
import subprocess
import sys
import time
from pathlib import Path
import tempfile
import unittest

from campaign_runner import execute, load_schedule, owned_scope_command, qualify, stop_owned_process
from codex_reasoner import MODEL
from owned_request_protocol import OwnedRequestProfile


class CampaignEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.terminal = {"payload": {"status": "measured",
            "lifecycle": {"bounded": True},
            "factual_quality": {"status": "passed", "checks": [{"passed": True}],
                                "evaluation_scope": "bounded_subquestion"}}}
        self.ledger = {"model": MODEL, "calls": [{"usage": {
            "input_tokens": 100, "output_tokens": 20}}]}

    def test_actual_measured_pass_retains_scope_and_usage(self):
        result = qualify(self.terminal, self.ledger, 0, False)
        self.assertEqual(result["status"], "passed")
        self.assertEqual(result["scope"], "bounded_subquestion")
        self.assertEqual(result["input_tokens"], 100)

    def test_exit_or_model_completion_alone_is_not_success(self):
        self.assertEqual(qualify({"payload": {"status": "passed"}},
            self.ledger, 0, False)["status"], "invalid_setup")
        self.assertEqual(qualify(self.terminal, {"calls": []},
            0, False)["status"], "invalid_setup")

    def test_watchdog_and_executor_failure_cannot_pass_oracles(self):
        self.assertEqual(qualify(self.terminal, self.ledger, 0, True)["status"],
                         "watchdog_failure")
        self.assertEqual(qualify(self.terminal, self.ledger, 1, False)["status"], "failed")

    def test_recorded_model_failure_is_failed_when_artifact_checks_pass(self):
        self.terminal["payload"]["setup_qualification"] = {"status": "passed"}
        self.terminal["payload"]["lifecycle"]["stop_reason"] = "modelFailed"
        self.ledger["calls"].append({
            "sequence": 2, "failure": "between_call_token_budget_exceeded"})
        result = qualify(self.terminal, self.ledger, 0, False)
        self.assertEqual(result["status"], "failed")
        self.assertEqual(result["quality"]["status"], "passed")
        self.assertEqual(result["model_calls"], 1)
        self.assertEqual(result["input_tokens"], 100)
        self.assertEqual(result["output_tokens"], 20)
        self.assertFalse(result["whole_original_question_completed"])

    def test_actual_invalid_setup_keeps_precedence_over_model_failure(self):
        self.terminal["payload"]["setup_qualification"] = {
            "status": "invalid_setup"}
        self.ledger["calls"].append({"failure": "response_schema"})
        self.assertEqual(qualify(self.terminal, self.ledger, 0, False)["status"],
                         "invalid_setup")

    def test_invalid_permission_setup_cannot_become_app_failure_or_pass(self):
        setup = {"status": "invalid_setup", "permission_selector_failures": [
            {"reason": "unmatched_saved_pause", "capability": "url_fetch"}]}
        self.terminal["payload"]["setup_qualification"] = setup
        self.terminal["payload"]["status"] = "runner_failed"
        self.terminal["payload"]["factual_quality"]["status"] = "failed"
        result = qualify(self.terminal, self.ledger, 1, False)
        self.assertEqual(result["status"], "invalid_setup")
        self.assertEqual(result["setup_qualification"], setup)
        self.assertEqual(result["model_calls"], 1)
        self.assertFalse(result["whole_original_question_completed"])
        self.assertEqual(qualify(self.terminal, self.ledger, 1, True)["status"],
                         "watchdog_failure")

    def test_unqualified_oracle_and_failed_check_cannot_pass(self):
        factual = self.terminal["payload"]["factual_quality"]
        factual["status"] = "not_qualified"
        self.assertEqual(qualify(self.terminal, self.ledger, 0, False)["status"],
                         "not_qualified")
        factual["status"] = "passed"
        factual["checks"][0]["passed"] = False
        self.assertEqual(qualify(self.terminal, self.ledger, 0, False)["status"],
                         "invalid_setup")

    def test_manifest_must_be_frozen_and_run_ids_unique(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            manifest = path / "task.json"
            manifest.write_text('{"id":"task-1"}')
            row = {"id": "pair-1", "backend": "app", "manifest": str(manifest),
                   "sha256": hashlib.sha256(manifest.read_bytes()).hexdigest()}
            schedule = {"version": 1, "model": MODEL,
                        "backends": {"app": {"command": ["executor", "{manifest}"]}},
                        "runs": [row]}
            file = path / "schedule.json"
            file.write_text(json.dumps(schedule))
            self.assertEqual(len(load_schedule(file)["runs"]), 1)
            manifest.write_text('{"id":"changed"}')
            with self.assertRaisesRegex(ValueError, "not_frozen"):
                load_schedule(file)
            row["sha256"] = hashlib.sha256(manifest.read_bytes()).hexdigest()
            schedule["runs"].append(row)
            file.write_text(json.dumps(schedule))
            with self.assertRaisesRegex(ValueError, "run_identity"):
                load_schedule(file)

    def test_declared_stale_transport_rejected_before_source_or_executor_admission(self):
        with tempfile.TemporaryDirectory() as temp:
            file = Path(temp) / "schedule.json"
            file.write_text(json.dumps({"version": 1, "model": MODEL,
                "reasoner_transport": "retired-permission-contaminated-transport",
                "source_snapshot": {"deliberately": "unreachable"}}))
            with self.assertRaisesRegex(ValueError, "campaign_reasoner_transport_mismatch"):
                load_schedule(file)

    def test_stale_manifest_transport_rejected_before_backend_or_staging(self):
        for declaration in ({"qualification": {"reasoner_transport": "retired-transport"}},
                            {"declared_reasoner_transport": "retired-transport"}):
            with self.subTest(declaration=declaration), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                manifest = root / "task.json"
                manifest.write_text(json.dumps({"id": "old-permission-context-task", **declaration}))
                row = {"id": "fresh-run", "backend": "app", "manifest": str(manifest),
                       "sha256": hashlib.sha256(manifest.read_bytes()).hexdigest()}
                output = root / "execution"
                with self.assertRaisesRegex(ValueError, "campaign_manifest_transport_mismatch"):
                    execute(row, {"command": ["must-not-launch"]}, output)
                self.assertFalse((output / "task.json").exists())
                self.assertFalse((output / "started.json").exists())

    def test_scope_is_fresh_owned_and_resource_bounded(self):
        settings = {"memory_bytes": 1024**3, "tasks": 128}
        command, unit = owned_scope_command(["flutter", "test"], settings)
        self.assertEqual(command[-2:], ["flutter", "test"])
        self.assertTrue(unit.startswith("unbound-research-"))
        self.assertNotEqual(unit, owned_scope_command(["flutter"], settings)[1])
        with self.assertRaisesRegex(ValueError, "unowned_systemd"):
            owned_scope_command(["systemd-run", "flutter"], None)
        with self.assertRaisesRegex(ValueError, "scope_resources"):
            owned_scope_command(["flutter"], {"memory_bytes": True, "tasks": 128})

    def test_retiring_scope_does_not_skip_children_when_wrapper_exited(self):
        from unittest.mock import Mock, patch
        process = Mock(pid=123)
        process.poll.return_value = 0
        state = Mock(returncode=0, stdout="active\n")
        with patch("campaign_runner.subprocess.run", return_value=state) as run, \
                patch("campaign_runner.os.killpg", side_effect=ProcessLookupError):
            stop_owned_process(process, "unbound-research-test.scope")
        self.assertEqual(run.call_args_list[1].args[0],
            ["systemctl", "--user", "stop", "unbound-research-test.scope"])
        process.wait.assert_not_called()

    def test_group_retirement_survives_wrapper_exit_and_escalates(self):
        from unittest.mock import Mock, patch, call
        for exited in (True, False):
            with self.subTest(exited=exited):
                process = Mock(pid=123)
                process.poll.return_value = 0 if exited else None
                with patch("campaign_runner.os.killpg") as kill, \
                        patch("campaign_runner.time.sleep"):
                    stop_owned_process(process)
                self.assertIn(call(123, signal.SIGTERM), kill.call_args_list)
                self.assertIn(call(123, signal.SIGKILL), kill.call_args_list)
                self.assertTrue(all(c.args[0] == 123 for c in kill.call_args_list))

    def test_real_group_retirement_kills_stubborn_orphan_and_preserves_foreign(self):
        child_code = "import signal,time;signal.signal(signal.SIGTERM,signal.SIG_IGN);print('ready',flush=True);time.sleep(30)"
        wrapper_code = (
            "import subprocess,sys;child=subprocess.Popen([sys.executable,'-c'," +
            repr(child_code) + "],stdout=subprocess.PIPE,text=True);" +
            "child.stdout.readline();print(child.pid,flush=True)")
        foreign = subprocess.Popen([sys.executable, "-c", "import time;time.sleep(30)"],
                                   start_new_session=True)
        process = subprocess.Popen([sys.executable, "-c", wrapper_code],
                                   stdout=subprocess.PIPE, text=True, start_new_session=True)
        try:
            child_pid = int(process.stdout.readline())
            process.wait(timeout=3)
            stop_owned_process(process)
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline:
                status = Path(f"/proc/{child_pid}/stat")
                if not status.exists() or status.read_text().split()[2] == "Z":
                    break
                time.sleep(0.02)
            else:
                self.fail("owned descendant survived group retirement")
            self.assertIsNone(foreign.poll())
        finally:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait(timeout=3)
            process.stdout.close()
            foreign.terminate()
            foreign.wait(timeout=3)

    def test_group_retirement_reports_permission_failure(self):
        from unittest.mock import Mock, patch
        process = Mock(pid=123)
        process.poll.return_value = 0
        with patch("campaign_runner.os.killpg", side_effect=PermissionError), \
                self.assertRaises(PermissionError):
            stop_owned_process(process)

    def test_group_retirement_signals_only_a_real_process_group(self):
        from unittest.mock import MagicMock, Mock, patch, call

        def retire(pid):
            process = Mock(pid=pid)
            process.poll.return_value = None
            with patch("campaign_runner.os.killpg") as kill, \
                    patch("campaign_runner.time.sleep") as sleep:
                stop_owned_process(process)
            return process, kill, sleep

        for pid in (MagicMock(), None, True, False, 0, 1, -1):
            with self.subTest(pid=pid):
                process, kill, sleep = retire(pid)
                kill.assert_not_called()
                sleep.assert_not_called()
                process.wait.assert_called_once_with(timeout=3)
        self.assertEqual(retire(4242)[1].call_args_list[0], call(4242, signal.SIGTERM))

    def test_interrupted_run_is_preserved_without_replaying_mutation(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            (directory / "started.json").write_text('{}')
            result = execute({"id": "first", "sha256": "frozen"}, {}, directory)
            self.assertEqual(result["status"], "interrupted_requires_new_run")
            self.assertFalse((directory / "reasoner-ledger.json").exists())
            self.assertEqual(execute({"id": "first", "sha256": "frozen"}, {},
                                    directory), result)
            with self.assertRaisesRegex(ValueError, "resume_manifest_mismatch"):
                execute({"id": "first", "sha256": "different"}, {}, directory)

    def test_v6_cancelled_unknown_usage_keeps_measured_subtotal_without_zero_total(self):
        # Unit scoring fixture, not physical PID-retirement evidence.
        from owned_request_protocol import json_digest
        profile = OwnedRequestProfile()
        self.ledger.update(transport=profile.transport_version,
                           owned_phases=sorted(profile.phases), run_id='unit-score')
        self.ledger['calls'][0].update(owned_state='settled', usage_status='measured')
        self.ledger['calls'].append(dict(owned_state='settled',
            usage_status='unknown_after_retirement', failure='own_model_cancelled'))
        for sequence, entry in enumerate(self.ledger['calls'], 1):
            ack = dict(version=1, run_id='unit-score', sequence=sequence,
                operation='model_retired', request_sha256='a'*64,
                transport=profile.transport_version, retirement_state='direct_child_reaped',
                direct_child_reaped=True, owned_pid=12345, returncode=0,
                failure=entry.get('failure'), descendant_retirement='not_credited_by_this_ack',
                inference_adapter_transport=None)
            entry.update(sequence=sequence, request_sha256='a'*64,
                         retirement_ack=ack, retirement_ack_sha256=json_digest(ack))
        result = qualify(self.terminal, self.ledger, 0, False, owned_profile=profile)
        self.assertEqual(result['status'], 'failed')
        self.assertFalse(result['usage_complete'])
        self.assertEqual(result['measured_input_tokens'], 100)
        self.assertEqual(result['measured_output_tokens'], 20)
        self.assertEqual(result['model_calls'], 2)
        self.assertEqual(result['known_usage_model_calls'], 1)
        self.assertEqual(result['ledger_request_attempts'], 2)
        for field in ('input_tokens', 'output_tokens', 'cached_input_tokens'):
            self.assertIsNone(result[field])
        self.assertFalse(result['whole_original_question_completed'])

    def test_v6_unsettled_or_wrong_ledger_never_passes_factual_artifacts(self):
        profile = OwnedRequestProfile()
        result = qualify(self.terminal, self.ledger, 0, False, owned_profile=profile)
        self.assertEqual(result['status'], 'invalid_setup')
        self.ledger.update(transport=profile.transport_version,
                           owned_phases=sorted(profile.phases))
        self.ledger['calls'][0].update(owned_state='executing',
                                      usage_status='unknown_until_settlement')
        result = qualify(self.terminal, self.ledger, 0, False, owned_profile=profile)
        self.assertEqual(result['status'], 'invalid_setup')
        self.assertFalse(result['usage_complete'])
        self.assertIsNone(result['input_tokens'])

    def test_v6_schedule_requires_explicit_matching_phases_before_source_access(self):
        profile = OwnedRequestProfile(phases=('main', 'compression', 'aux_ocr'))
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / 'schedule.json'
            schedule = dict(version=1, model=MODEL,
                reasoner_transport=profile.transport_version,
                owned_reasoner_phases=['main', 'compression'],
                source_snapshot={'must': 'not be reached'})
            path.write_text(json.dumps(schedule))
            with self.assertRaisesRegex(ValueError, 'owned_transport_or_phase'):
                load_schedule(path, owned_profile=profile)
            with self.assertRaisesRegex(ValueError, 'reasoner_transport_mismatch'):
                load_schedule(path)

    def test_v6_manifest_missing_phase_refused_before_staging_or_executor(self):
        profile = OwnedRequestProfile()
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary); manifest = root / 'task.json'
            manifest.write_text(json.dumps(dict(id='fresh',
                declared_reasoner_transport=profile.transport_version)))
            row = dict(id='fresh-run', backend='app', manifest=str(manifest),
                sha256=hashlib.sha256(manifest.read_bytes()).hexdigest())
            with self.assertRaisesRegex(ValueError, 'owned_transport_or_phase'):
                execute(row, {'command': ['must-not-launch']}, root / 'output',
                        owned_profile=profile)
            self.assertFalse((root / 'output' / 'task.json').exists())
            self.assertFalse((root / 'output' / 'started.json').exists())

    def test_v6_cannot_resume_v5_receipt_even_with_same_manifest_hash(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'receipt.json').write_text(json.dumps(dict(manifest_sha256='same')))
            with self.assertRaisesRegex(ValueError, 'resume_owned_profile'):
                execute(dict(id='fresh', sha256='same'), {}, root,
                        owned_profile=OwnedRequestProfile())

    def test_v6_interrupted_admission_preserves_profile_and_never_replays(self):
        from campaign_runner import owned_metadata
        profile = OwnedRequestProfile()
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'started.json').write_text(json.dumps(owned_metadata(profile)))
            row = dict(id='fresh', sha256='same')
            first = execute(row, {}, root, owned_profile=profile)
            self.assertEqual(first['status'], 'interrupted_requires_new_run')
            self.assertEqual(execute(row, {}, root, owned_profile=profile), first)
            self.assertFalse((root / 'reasoner-ledger.json').exists())

    def test_v6_actual_executor_uses_owned_driver_and_truthful_no_child_ack(self):
        import sys
        from unittest.mock import patch
        from codex_reasoner import ReasonerFailure
        profile = OwnedRequestProfile()
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary); manifest = root / 'task.json'
            manifest.write_text(json.dumps(dict(id='controlled-no-inference',
                declared_reasoner_transport=profile.transport_version,
                owned_reasoner_phases=sorted(profile.phases),
                budgets=dict(seconds=5, model_calls=1, tokens=1000, per_call_seconds=1))))
            executor = root / 'executor.py'
            executor.write_text('''import json,pathlib,sys,time
d=pathlib.Path(sys.argv[1]); task=json.loads(pathlib.Path(sys.argv[2]).read_text())
run=task['id']; transport=task['declared_reasoner_transport']
request=dict(version=1,run_id=run,sequence=1,operation='model_request',payload=dict(
 run_id=run,model_request_seq=1,request_kind='main',reasoner_transport=transport,messages=[],tools=[]))
temporary=d/'request.tmp'; temporary.write_text(json.dumps(request)); temporary.rename(d/'model-000001.request.json')
deadline=time.monotonic()+4
while not (d/'model-000001.retired.json').exists():
 if time.monotonic()>deadline: raise RuntimeError('controlled_ack_deadline')
 time.sleep(.02)
ack=json.loads((d/'model-000001.retired.json').read_text())
assert ack['retirement_state']=='no_child_started'
temporary=d/'terminal.tmp'; temporary.write_text(json.dumps(dict(version=1,run_id=run,
 operation='terminal',payload=dict(status='failed')))); temporary.rename(d/'terminal.json')
''')
            row = dict(id='controlled-v6', backend='app', manifest=str(manifest),
                sha256=hashlib.sha256(manifest.read_bytes()).hexdigest())
            backend = dict(command=[sys.executable, str(executor), '{exchange}', '{manifest}'])
            with patch('bridge_driver.reason', side_effect=ReasonerFailure('controlled_before_child')) as reason, \
                    patch('campaign_runner.stop_owned_process', wraps=stop_owned_process) as retire:
                result = execute(row, backend, root / 'output', owned_profile=profile)
            self.assertEqual(reason.call_count, 1)
            retire.assert_called_once()
            self.assertIsNone(retire.call_args.args[1])
            self.assertEqual(result['status'], 'failed')
            self.assertEqual(result['executor_returncode'], 0)
            self.assertEqual(result['reasoner_transport'], profile.transport_version)
            self.assertTrue(result['usage_complete'])
            self.assertEqual(result['model_calls'], 0)
            ledger = json.loads((root / 'output' / 'reasoner-ledger.json').read_text())
            self.assertEqual(ledger['transport'], profile.transport_version)
            self.assertEqual(ledger['calls'][0]['owned_state'], 'settled')
            self.assertEqual(ledger['calls'][0]['retirement_ack']['owned_pid'], None)


if __name__ == "__main__":
    unittest.main()
