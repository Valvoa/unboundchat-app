# SPDX-License-Identifier: MIT
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
from local_source_observer import snapshot
from local_source_qualification import qualify
from score_hermes_task import score


class LocalSourceQualificationTest(unittest.TestCase):
    def test_full_scorer_requires_bound_dispatch_result_not_code_stdout(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'source.csv'
            path.write_bytes(b'count\n42\n')
            observed = snapshot(path)
            task = dict(id='synthetic-local', qualification=dict(source_status='qualified',
                oracle_status='qualified', scope='bounded_subquestion_not_whole_original'),
                oracles=dict(artifacts=[], required_local_sources=[dict(path='/chat/source.csv',
                    sha256=observed['sha256'], required_tool='read_file', encoding='text', offset=2, limit=1)]))
            content = '2|42'
            receipt = dict(name='read_file', tool_call_id='source-read', local_source_read_receipts=[
                dict(before=observed, after=observed, stable=True, successful=True, offset=2, limit=1,
                    returned_content_sha256=hashlib.sha256(content.encode()).hexdigest())])
            messages = [dict(role='assistant',tool_calls=[dict(id='source-read',function=dict(
                name='read_file',arguments=json.dumps(dict(path=str(path),offset=2,limit=1))))]),
                dict(role='tool',tool_call_id='source-read',content=json.dumps(dict(content=content)))]
            result = dict(result=dict(completed=True, failed=False, messages=messages),
                          local_source_call_receipts=[receipt])
            mapping = dict(artifact_paths={},seed_paths={'/chat/source.csv':str(path)})
            terminal = dict(payload=dict(status='completed'))
            self.assertEqual(score(task,mapping,result,terminal)['status'],'passed')
            messages[0]['tool_calls'][0]['function']['name'] = 'execute_code'
            self.assertEqual(score(task,mapping,result,terminal)['status'],'failed')
            messages[0]['tool_calls'][0]['function']['name'] = 'read_file'
            messages[1]['tool_call_id'] = 'other-read'
            self.assertEqual(score(task,mapping,result,terminal)['status'],'failed')

    def test_exact_text_range_and_returned_slice_are_required(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'source.csv'
            path.write_bytes(b'count\n42\n99\n')
            requirement = dict(path='/chat/source.csv', sha256=hashlib.sha256(path.read_bytes()).hexdigest(),
                required_tool='read_file', encoding='text', offset=2, limit=1)
            observed = snapshot(path)
            read = dict(before=observed, after=observed, stable=True, successful=True,
                offset=2, limit=1, returned_content_sha256=hashlib.sha256(b'2|42').hexdigest())
            calls = [dict(name='read_file', tool_call_id='slice', local_source_read_receipts=[read])]
            args = ([requirement], {'/chat/source.csv':str(path)}, calls,
                    {'slice':hashlib.sha256(b'2|42').hexdigest()})
            self.assertEqual(qualify(*args)['status'], 'passed')
            read['limit'] = 2
            self.assertEqual(qualify(*args)['status'], 'failed')
            read['limit'] = 1
            read['returned_content_sha256'] = hashlib.sha256(b'2|99').hexdigest()
            self.assertEqual(qualify(*args)['status'], 'failed')

    def test_matching_actual_read_and_unchanged_source_are_both_required(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'source.csv'
            path.write_bytes(b'count\n42\n')
            requirement = dict(path='/chat/source.csv', sha256=hashlib.sha256(path.read_bytes()).hexdigest(),
                               required_tool='execute_code')
            observed = snapshot(path)
            call = dict(name='read_file', tool_call_id='read-1', local_source_read_receipts=[
                dict(before=observed, after=observed, stable=True, successful=True)])
            args = ([requirement], {'/chat/source.csv':str(path)}, [call])
            self.assertEqual(qualify(*args, {'read-1'})['status'], 'passed')
            self.assertEqual(qualify(*args, set())['status'], 'failed')
            call['name'] = 'execute_code'
            self.assertEqual(qualify(*args, {'read-1'})['status'], 'failed')
            call['name'] = 'read_file'
            path.write_bytes(b'count\n99\n')
            self.assertEqual(qualify(*args, {'read-1'})['status'], 'failed')
