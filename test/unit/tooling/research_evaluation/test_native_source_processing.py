# SPDX-License-Identifier: MIT
import copy
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
from local_source_observer import arguments_sha256, dispatch_scope, native_dispatch_receipt, snapshot
from local_source_qualification import PROCESSING_CONTRACT, qualify, successful_native_dispatches, validate_readback_contract, validate_processing_sources
from tool_worker_client import OriginalToolWorker


class NativeSourceProcessingTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / 'source.txt'
        self.path.write_text('alpha\nbeta\ngamma\ndelta\nepsilon\n')
        self.requirements = [dict(path='/chat/source.txt', sha256=hashlib.sha256(self.path.read_bytes()).hexdigest(),
                                  required_tool='read_file', encoding='text', offset=2, limit=2)]
        self.args = dict(code='from hermes_tools import read_file\nprint(read_file("source.txt", offset=1, limit=4))')
        self.identity = 'native-1'
        self.body = dict(status='success', exit_code=0, output='processed', stdout_truncated=True)
        self.messages = [dict(role='assistant', tool_calls=[dict(id=self.identity,
            function=dict(name='execute_code', arguments=json.dumps(self.args)))]),
            dict(role='tool', tool_call_id=self.identity, content=json.dumps(self.body))]
        before = snapshot(self.path)
        dispatch = native_dispatch_receipt('execute_code', self.args, self.identity, self.body, True)
        dispatch['arguments_match_input'] = True
        self.calls = [dict(name='execute_code', tool_call_id=self.identity, native_source_dispatch_receipt=dispatch,
            local_source_read_receipts=[dict(observer_contract='observed_file_operations_v2',
                boundary='original_file_operations.read_file', parent_tool='execute_code',
                parent_tool_call_id=self.identity, parent_arguments_sha256=arguments_sha256(self.args),
                parent_code_sha256=hashlib.sha256(self.args['code'].encode()).hexdigest(),
                before=before, after=copy.deepcopy(before), stable=True, successful=True, offset=1, limit=4,
                returned_content_sha256=hashlib.sha256(b'1|alpha\n2|beta\n3|gamma\n4|delta').hexdigest())])]

    def proof(self, calls=None, messages=None):
        return qualify(self.requirements, {'/chat/source.txt':str(self.path)}, calls or self.calls, {},
                       contract=PROCESSING_CONTRACT, successful_dispatches=successful_native_dispatches(messages or self.messages))

    def test_complete_superset_nested_processing_with_truncated_stdout_is_explicit(self):
        result = self.proof()
        self.assertEqual(result['status'], 'passed')
        read = result['checks'][0]['observations'][0]
        self.assertTrue(read['stdout_truncated'])
        self.assertFalse(read['source_slice_delivered_to_main'])
        self.assertFalse(result['checks'][0]['whole_file_content_delivered'])
        self.assertEqual(qualify(self.requirements, {'/chat/source.txt':str(self.path)}, self.calls, {})['status'], 'failed')

    def test_missing_disjoint_truncated_forged_stale_failed_parent_rejected(self):
        for field, value in [('offset',3),('limit',2),('limit',1),('parent_tool_call_id','forged'),
                             ('parent_code_sha256','0'*64),('stable',False),
                             ('returned_content_sha256',hashlib.sha256(b'1|alpha\n2|beta\n3|gamma').hexdigest())]:
            with self.subTest(field=field,value=value):
                calls = copy.deepcopy(self.calls)
                calls[0]['local_source_read_receipts'][0][field] = value
                self.assertEqual(self.proof(calls)['status'],'failed')
        for field, value in [('successful',False),('arguments_match_input',False),('arguments_sha256','0'*64),
                             ('original_dispatcher_called',False),('stdout_truncated',False)]:
            calls=copy.deepcopy(self.calls); calls[0]['native_source_dispatch_receipt'][field]=value
            self.assertEqual(self.proof(calls)['status'],'failed')
        messages=copy.deepcopy(self.messages); messages[1]['content']=json.dumps(dict(status='error',exit_code=1))
        self.assertEqual(self.proof(messages=messages)['status'],'failed')
        messages=copy.deepcopy(self.messages); messages.append(copy.deepcopy(messages[1]))
        self.assertEqual(self.proof(messages=messages)['status'],'failed')
        self.path.write_text('alpha\nbeta\ngamma\nchanged\nepsilon\n')
        self.assertEqual(self.proof()['status'],'failed')

    def test_unknown_or_null_mode_rejected(self):
        for value in [None,'wrong',True]:
            with self.assertRaises(ValueError):
                validate_readback_contract(dict(qualification=dict(local_source_contract=value)))
        validate_readback_contract({})
        validate_readback_contract(dict(qualification=dict(local_source_contract=PROCESSING_CONTRACT)))

    def test_missing_or_oversized_changed_seed_refused_without_open(self):
        self.path.unlink()
        with patch.object(Path, 'open', side_effect=AssertionError('Refused seed must not be opened')):
            self.assertEqual(self.proof()['status'], 'failed')
        self.path.write_bytes(b'x' * (8 * 1024 * 1024 + 1))
        with patch.object(Path, 'open', side_effect=AssertionError('Oversized seed must not be opened')):
            self.assertEqual(self.proof()['status'], 'failed')

    def test_snapshot_read_is_bounded_even_if_file_grows_after_stat(self):
        class GrowingStream:
            def __enter__(self): return self
            def fileno(self): return original_stream.fileno()
            def __exit__(self, *args): return False
            def read(self, bound):
                self.bound = bound
                return b'x' * bound
        original_stream = self.path.open('rb')
        self.addCleanup(original_stream.close)
        stream = GrowingStream()
        with patch.object(Path, 'open', return_value=stream):
            self.assertIsNone(snapshot(self.path))
        self.assertEqual(stream.bound, 8 * 1024 * 1024 + 1)

    def test_actual_growth_after_path_stat_before_open_is_refused(self):
        original_open = Path.open
        def grow_then_open(path, *args, **kwargs):
            with original_open(path, 'ab') as append:
                append.write(b'x' * (8 * 1024 * 1024 + 1))
            return original_open(path, *args, **kwargs)
        with patch.object(Path, 'open', grow_then_open):
            self.assertIsNone(snapshot(self.path))
        self.assertGreater(self.path.stat().st_size, 8 * 1024 * 1024)

    def test_new_mode_rejects_binary_pdf_invalid_utf8_and_missing_rows_before_prepare(self):
        from prepare_hermes_task import prepare
        import base64
        for data, tool, encoding, offset, limit, mime in [
                (b'%PDF-ascii', 'pdf_read', 'base64', 1, 1, 'application/pdf'),
                (b'%PDF-ascii', 'read_file', 'text', 1, 1, 'application/pdf'),
                (b'alpha\nbeta\n', 'execute_code', 'base64', 1, 1, 'text/plain'),
                (b'\xff\n', 'read_file', 'text', 1, 1, 'text/plain'),
                (b'alpha\nbeta\n', 'read_file', 'text', 2, 2, 'text/plain')]:
            digest = hashlib.sha256(data).hexdigest()
            task = dict(version=1,id='invalid-text-processing',question='Controlled admission.', source_routes=[],
                seed_files=[dict(path='/chat/source.txt',mime_type=mime,content_base64=base64.b64encode(data).decode())],
                oracles=dict(artifacts=[],required_local_sources=[dict(path='/chat/source.txt',sha256=digest,
                    required_tool=tool,encoding=encoding,offset=offset,limit=limit)]),
                qualification=dict(source_status='qualified',oracle_status='qualified',scope='controlled',local_source_contract=PROCESSING_CONTRACT))
            with self.assertRaises(ValueError): validate_processing_sources(task,{'/chat/source.txt':data})
            manifest=Path(self.temp.name)/'invalid-text.json';manifest.write_text(json.dumps(task))
            with self.assertRaises(ValueError): prepare(manifest,Path(self.temp.name)/'refused-corpus',Path(self.temp.name)/'refused-profile',allow_local_source_reads=True)
            self.assertFalse((Path(self.temp.name)/'refused-corpus').exists())
            legacy=copy.deepcopy(task);legacy['qualification'].pop('local_source_contract')
            validate_processing_sources(legacy,{'/chat/source.txt':data})

    def test_prepare_rejects_unknown_contract_before_workspace_or_model(self):
        from prepare_hermes_task import prepare
        for value in [None, 'unsupported', True]:
            manifest = Path(self.temp.name) / 'invalid-task.json'
            manifest.write_text(json.dumps(dict(version=1, id='invalid-contract', question='Controlled guard.',
                seed_files=[], source_routes=[], source_receipts=[], oracles=dict(artifacts=[]),
                qualification=dict(local_source_contract=value))))
            corpus, profile = Path(self.temp.name)/'never-corpus', Path(self.temp.name)/'never-profile'
            with self.assertRaisesRegex(ValueError, 'Unsupported local source qualification contract'):
                prepare(manifest, corpus, profile)
            self.assertFalse(corpus.exists())
            self.assertFalse(profile.exists())

    def test_dispatch_scope_thread_visible_overlap_rejected_and_cleared(self):
        import local_source_observer as observer
        seen=[]
        with dispatch_scope('execute_code',self.args,self.identity):
            thread=threading.Thread(target=lambda:seen.append(dict(observer._active_dispatch)))
            thread.start();thread.join()
            with self.assertRaises(ValueError):
                with dispatch_scope('read_file',{},'other'): pass
        self.assertEqual(seen[0]['parent_tool_call_id'],self.identity)
        self.assertIsNone(observer._active_dispatch)


@unittest.skipUnless(os.environ.get('UNBOUND_HERMES_UPSTREAM') and os.environ.get('UNBOUND_HERMES_PYTHON'),
                    'Pinned original interpreter required; a skip is not native qualification.')
class ActualNativeSourceProcessingTest(unittest.TestCase):
    def test_actual_native_direct_superset_nested_and_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            base=Path(directory); workspace=base/'workspace';workspace.mkdir();corpus=base/'corpus';corpus.mkdir()
            path=workspace/'source.txt';path.write_text('alpha\nbeta\ngamma\ndelta\nepsilon\n')
            requirements=[dict(path='/chat/source.txt',sha256=hashlib.sha256(path.read_bytes()).hexdigest(),
                               required_tool='read_file',encoding='text',offset=2,limit=2)]
            worker=OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],os.environ['UNBOUND_HERMES_UPSTREAM'],
                corpus,base/'profile',dict(sources={}),workspace=workspace,timeout=30)
            try:
                scenarios=[('direct','read_file',dict(path=str(path),offset=2,limit=2),True),
                    ('superset','read_file',dict(path=str(path),offset=1,limit=4),True),
                    ('nested','execute_code',dict(code='from hermes_tools import read_file\n'
                        f'data=read_file({str(path)!r}, offset=1, limit=5)\nprint(len(data["content"]))'),True),
                    ('nested-truncated','execute_code',dict(code='from hermes_tools import read_file\n'
                        f'data=read_file({str(path)!r}, offset=2, limit=4)\nprint("x"*300000)'),True),
                    ('failed-parent','execute_code',dict(code='from hermes_tools import read_file\n'
                        f'data=read_file({str(path)!r}, offset=2, limit=3)\nraise RuntimeError("controlled_failure")'),False)]
                for identity,name,args,expected in scenarios:
                    actual=worker.call(name,args,'native-source-processing-314',identity)
                    messages=[dict(role='assistant',tool_calls=[dict(id=identity,function=dict(name=name,arguments=json.dumps(args)))]),
                              dict(role='tool',tool_call_id=identity,content=actual)]
                    result=qualify(requirements,{'/chat/source.txt':str(path)},worker.receipts,{},contract=PROCESSING_CONTRACT,
                                   successful_dispatches=successful_native_dispatches(messages))
                    self.assertEqual(result['status'],'passed' if expected else 'failed',identity)
                    if identity == 'nested-truncated':
                        self.assertTrue(result['checks'][0]['observations'][0]['stdout_truncated'])
            finally: worker.close()

if __name__ == '__main__': unittest.main()
