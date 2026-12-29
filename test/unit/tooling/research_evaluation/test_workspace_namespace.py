# SPDX-License-Identifier: MIT
import json
import os
import subprocess
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
from tool_worker_client import OriginalToolWorker
from filesystem_policy import EvaluationFilesystemPolicy
from workspace_namespace import task_namespace
from isolation import sandbox_command


class WorkspaceNamespaceAdmissionTest(unittest.TestCase):
    def test_canonical_alias_only_authorizes_exact_workspace_and_rejects_symlinks(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            workspace = base / 'workspace'
            workspace.mkdir()
            corpus = base / 'corpus'
            corpus.mkdir()
            policy = EvaluationFilesystemPolicy(workspace,corpus,workspace_namespace='virtual_chat_v2')
            call = lambda path: [dict(name='read_file',arguments_json=json.dumps(dict(path=path)))]
            policy.authorize(call('/chat'))
            policy.authorize(call('/chat/child.txt'))
            for path in ['/chat/../control','/chat//child','/chat/./child','/chat/child/',str(base/'judge.json')]:
                with self.subTest(path=path), self.assertRaises(ValueError):
                    policy.authorize(call(path))
            (workspace/'escape').symlink_to(corpus,target_is_directory=True)
            with self.assertRaises(ValueError):
                policy.authorize(call('/chat/escape/source.html'))
            with self.assertRaises(ValueError):
                policy.authorize(call(str(workspace/'escape/source.html')))
            legacy = EvaluationFilesystemPolicy(workspace,corpus)
            with self.assertRaises(ValueError):
                legacy.authorize(call('/chat'))

    def test_unknown_and_null_namespace_declarations_fail_admission(self):
        for value in [None,True,'virtual_chat_v1',{'root':'/'}]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                task_namespace(dict(qualification=dict(workspace_namespace=value)))
        self.assertIsNone(task_namespace(dict(qualification={})))


@unittest.skipUnless(os.environ.get('UNBOUND_HERMES_UPSTREAM') and os.environ.get('UNBOUND_HERMES_PYTHON'),
    'Pinned original interpreter required; no skip qualifies namespace fairness.')
class ActualVirtualWorkspaceNamespaceTest(unittest.TestCase):
    def test_front_namespace_mount_is_same_workspace_and_excludes_control_sentinel(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            profile = base/'front-profile'
            workspace = profile/'workspace'
            workspace.mkdir(parents=True)
            artifact = workspace/'artifact.txt'
            artifact.write_text('Bounded front namespace.\n')
            sentinel = base/'control-sentinel.txt'
            sentinel.write_text('Protected outside workspace.')
            corpus = base/'corpus'
            corpus.mkdir()
            script = 'import os,json;print(json.dumps(dict(same_inode=os.stat("/chat/artifact.txt").st_ino==os.stat('+repr(str(artifact))+').st_ino,control_hidden=not os.path.exists('+repr(str(sentinel))+'))))'
            command = sandbox_command(os.environ['UNBOUND_HERMES_PYTHON'],
                os.environ['UNBOUND_HERMES_UPSTREAM'],corpus,profile,base/'exchange',
                ['-c',script],workspace_namespace='virtual_chat_v2')
            completed = subprocess.run(command,capture_output=True,text=True,timeout=25,check=True)
            self.assertEqual(json.loads(completed.stdout),dict(same_inode=True,control_hidden=True))

    def test_original_tools_use_real_chat_mount_and_bound_readback_identity(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            corpus = base / 'corpus'
            corpus.mkdir()
            workspace = base / 'workspace'
            workspace.mkdir()
            artifact = workspace / 'artifact.txt'
            artifact.write_text('Controlled workspace evidence.\n')
            manifest = dict(sources={}, workspace_namespace='virtual_chat_v2')
            worker = OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],
                os.environ['UNBOUND_HERMES_UPSTREAM'], corpus, base / 'profile',
                manifest, workspace=workspace, timeout=25)
            try:
                read = json.loads(worker.call('read_file',dict(path='/chat/artifact.txt'),
                                              'namespace-proof','virtual-read'))
                self.assertFalse(read.get('not_found'))
                self.assertIn('Controlled workspace evidence.',read['content'])
                observed = worker.receipts[-1]['local_source_read_receipts'][0]
                self.assertEqual(observed['before']['path'],str(artifact))
                self.assertEqual(observed['requested_path'],'/chat/artifact.txt')
                self.assertTrue(observed['stable'])
                found = json.loads(worker.call('search_files',dict(path='/chat',pattern='artifact.txt',target='files'),
                                               'namespace-proof','virtual-search'))
                self.assertGreater(found['total_count'],0)
                written = json.loads(worker.call('write_file',dict(path='/chat/artifact.txt',content='Updated bounded artifact.\n'),
                                                 'namespace-proof','virtual-write'))
                self.assertFalse(written.get('error'))
                self.assertEqual(artifact.read_text(),'Updated bounded artifact.\n')
                self.assertTrue(all(not call['network_violations'] for call in worker.receipts))
            finally:
                worker.close()
