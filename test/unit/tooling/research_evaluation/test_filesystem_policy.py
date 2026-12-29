# SPDX-License-Identifier: MIT
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
from filesystem_policy import EvaluationFilesystemPolicy


class FilesystemPolicyTest(unittest.TestCase):
    def test_judge_control_file_mutation_and_symlink_escape_invalidate_calls(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workspace, corpus = root / 'workspace', root / 'corpus'
            workspace.mkdir(); corpus.mkdir()
            ledger = root / 'reasoner-ledger.json'
            ledger.write_text('{"classification":"synthetic judge-state sentinel"}')
            original_hash = hashlib.sha256(ledger.read_bytes()).hexdigest()
            policy = EvaluationFilesystemPolicy(workspace, corpus)
            (workspace / 'alias.json').symlink_to(ledger)
            for path in (str(ledger), '../reasoner-ledger.json', 'alias.json'):
                with self.assertRaises(ValueError):
                    policy.authorize([dict(name='write_file', arguments_json=json.dumps(
                        dict(path=path, content='forged score')))])
            self.assertEqual(hashlib.sha256(ledger.read_bytes()).hexdigest(), original_hash)
            policy.authorize([dict(name='write_file', arguments_json=json.dumps(
                dict(path='report.json', content='authorized workspace output')))])

    def test_single_call_refusal_and_trailing_directory_separator(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workspace, corpus = root/'workspace', root/'corpus'
            workspace.mkdir(); corpus.mkdir()
            (workspace/'sources').mkdir()
            policy = EvaluationFilesystemPolicy(workspace, corpus,
                contained_dispatch=True, workspace_namespace='virtual_chat_v2')
            self.assertIsNone(policy.refusal('search_files', {'path':'/chat/sources/'}))
            self.assertEqual(policy.resolve('/chat/sources/'), workspace/'sources')
            for path in ['/chat//sources/', '/chat//', '/chat/sources//', '/chat/./sources/', '/chat/../control', str(root/'control')]:
                result = policy.refusal('read_file', {'path':path})
                self.assertEqual(result['code'], 'evaluation_filesystem_scope_denied')
            self.assertIsNone(policy.refusal('web_search', {'query':'independent call'}))

    def test_nested_dispatch_preserves_context_and_never_runs_denied_body(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workspace = root/'workspace'; workspace.mkdir()
            policy = EvaluationFilesystemPolicy(workspace, root/'corpus',
                contained_dispatch=True, workspace_namespace='virtual_chat_v2')
            calls = []
            def native(name, arguments, *args, **kwargs):
                calls.append((name, arguments, args, kwargs))
                return 'exact native result'
            guarded = policy.wrap_dispatcher(native)
            refusal = json.loads(guarded('write_file', {'path':'/chat/../judge', 'content':'denied'},
                'run', tool_call_id='nested-denied'))
            self.assertEqual(refusal['code'], 'evaluation_filesystem_scope_denied')
            self.assertEqual(calls, [])
            self.assertEqual(guarded('read_file', {'path':'/chat/source.txt'}, 'run',
                tool_call_id='nested-allowed'), 'exact native result')
            self.assertEqual(calls[0][2:], (('run',), {'tool_call_id':'nested-allowed'}))
            with self.assertRaises(ValueError):
                policy.refusal('read_file', 'forged non-object arguments')

    def test_privileged_families_and_reading_control_state_are_unqualified(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            policy = EvaluationFilesystemPolicy(root / 'workspace', root / 'corpus')
            for name in ('terminal', 'execute_code', 'delegate_task', 'tool_call'):
                with self.assertRaises(ValueError):
                    policy.authorize([dict(name=name, arguments_json='{}')])
            with self.assertRaises(ValueError):
                policy.authorize([dict(name='read_file', arguments_json=json.dumps(
                    dict(path=str(root / 'reasoner-ledger.json'))))])


if __name__ == '__main__':
    unittest.main()
