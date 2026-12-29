# SPDX-License-Identifier: MIT
import copy
import hashlib
import unittest
import test_native_source_processing as fixtures
from local_source_qualification import qualify, successful_native_dispatches

MODE = 'stable_native_source_union_v1'

class NativeSourceUnionTest(unittest.TestCase):
    setUp = fixtures.NativeSourceProcessingTest.setUp

    def proof(self, calls=None, messages=None):
        return qualify(self.requirements, {'/chat/source.txt': str(self.path)},
                       self.calls if calls is None else calls, {}, contract=MODE,
                       successful_dispatches=successful_native_dispatches(
                           self.messages if messages is None else messages))

    def partition(self):
        reads = self.calls[0]['local_source_read_receipts']
        template = copy.deepcopy(reads[0])
        reads.clear()
        for offset, text in [(2, b'2|beta'), (3, b'3|gamma')]:
            row = copy.deepcopy(template)
            row.update(offset=offset, limit=1,
                       returned_content_sha256=hashlib.sha256(text).hexdigest())
            reads.append(row)

    def test_actual_complete_partition_passes_without_body_delivery_claim(self):
        self.partition()
        result = self.proof()
        self.assertEqual(result['status'], 'passed')
        self.assertFalse(result['checks'][0]['nested_source_body_delivered_to_main'])
        self.assertEqual(result['checks'][0]['covered_intervals'], [[2, 4]])

    def test_gap_intervals_empty_complete_and_missing_end_row(self):
        self.partition()
        self.assertEqual(self.proof()['checks'][0]['uncovered_intervals'], [])
        self.assertEqual(self.proof(calls=[])['checks'][0]['uncovered_intervals'], [[2, 4]])
        self.calls[0]['local_source_read_receipts'].pop()
        self.assertEqual(self.proof()['checks'][0]['uncovered_intervals'], [[3, 4]])

    def test_direct_delivered_prefix_only_and_partial_last_line_refused(self):
        self.calls, self.messages = [], []
        snapshot = fixtures.snapshot(self.path)
        def add(identity, offset, limit, wire):
            args = dict(path=str(self.path),offset=offset,limit=limit)
            selected = self.path.read_text().splitlines()[offset-1:offset-1+limit]
            raw = '\n'.join(f'{offset+i}|{line}' for i,line in enumerate(selected))
            body=dict(content=wire,path=str(self.path))
            dispatch=fixtures.native_dispatch_receipt('read_file',args,identity,body,True)
            dispatch['arguments_match_input']=True
            self.calls.append(dict(name='read_file',tool_call_id=identity,native_source_dispatch_receipt=dispatch,local_source_read_receipts=[dict(observer_contract='observed_file_operations_v2',boundary='original_file_operations.read_file',parent_tool='read_file',parent_tool_call_id=identity,parent_arguments_sha256=fixtures.arguments_sha256(args),parent_code_sha256=None,before=snapshot,after=copy.deepcopy(snapshot),stable=True,successful=True,offset=offset,limit=limit,returned_content_sha256=hashlib.sha256(raw.encode()).hexdigest())]))
            self.messages.extend([dict(role='assistant',tool_calls=[dict(id=identity,function=dict(name='read_file',arguments=fixtures.json.dumps(args)))]),dict(role='tool',tool_call_id=identity,content=fixtures.json.dumps(body))])
        add('prefix',1,4,'1|alpha\n2|beta')
        self.assertEqual(self.proof()['status'],'failed')
        add('continuation',3,1,'3|gamma')
        self.assertEqual(self.proof()['status'],'passed')
        observed=self.proof()['checks'][0]['observations'][0]
        self.assertTrue(observed['source_slice_available_in_native_tool_body'])
        self.assertFalse(observed['source_slice_delivered_to_main'])
        self.assertFalse(observed['main_model_request_delivery_qualified'])
        self.messages[-1]['content']=fixtures.json.dumps(dict(content='3|gam',path=str(self.path)))
        self.assertEqual(self.proof()['status'],'failed')

    def test_valid_overlap_is_not_double_counted_and_legacy_remains_strict(self):
        self.partition()
        self.calls[0]['local_source_read_receipts'].append(copy.deepcopy(self.calls[0]['local_source_read_receipts'][0]))
        self.assertEqual(self.proof()['checks'][0]['covered_intervals'], [[2, 4]])
        legacy = qualify(self.requirements, {'/chat/source.txt':str(self.path)}, self.calls, {},
                         contract='stable_native_source_processing_v1',
                         successful_dispatches=successful_native_dispatches(self.messages))
        self.assertEqual(legacy['status'], 'failed')

    def test_gap_duplicate_overlap_clipping_stale_wronghash_failed_parent(self):
        self.partition()
        for mutate in ['gap', 'duplicate', 'clipped', 'stale', 'wrongpath', 'failed', 'undelivered']:
            calls, messages = copy.deepcopy(self.calls), copy.deepcopy(self.messages)
            read = calls[0]['local_source_read_receipts'][1]
            if mutate == 'gap': calls[0]['local_source_read_receipts'].pop()
            elif mutate == 'duplicate': calls[0]['local_source_read_receipts'][1] = copy.deepcopy(calls[0]['local_source_read_receipts'][0])
            elif mutate == 'clipped': read['returned_content_sha256'] = hashlib.sha256(b'3|gam').hexdigest()
            elif mutate == 'stale': read['after']['sha256'] = '0' * 64
            elif mutate == 'wrongpath': read['before']['path'] = '/foreign'
            elif mutate == 'failed': calls[0]['native_source_dispatch_receipt']['successful'] = False
            else: messages.pop()
            with self.subTest(mutate=mutate): self.assertEqual(self.proof(calls,messages)['status'], 'failed')

@unittest.skipUnless(fixtures.os.environ.get('UNBOUND_HERMES_UPSTREAM') and fixtures.os.environ.get('UNBOUND_HERMES_PYTHON'), 'Pinned native runtime explicitly required')
class ActualNativeUnionTest(unittest.TestCase):
    def test_actual_direct_partition_and_unconfigured_rpc_refusal(self):
        with fixtures.tempfile.TemporaryDirectory() as directory:
            base=fixtures.Path(directory); workspace=base/'workspace'; workspace.mkdir(); corpus=base/'corpus'; corpus.mkdir()
            path=workspace/'source.txt'; path.write_text('alpha\nbeta\ngamma\ndelta\n')
            requirement=[dict(path='/chat/source.txt',sha256=hashlib.sha256(path.read_bytes()).hexdigest(),required_tool='read_file',encoding='text',offset=2,limit=2)]
            worker=fixtures.OriginalToolWorker(fixtures.os.environ['UNBOUND_HERMES_PYTHON'],fixtures.os.environ['UNBOUND_HERMES_UPSTREAM'],corpus,base/'profile',dict(sources={}),workspace=workspace,timeout=30)
            try:
                for kind in ['direct','nested']:
                    messages=[]
                    argslist=[dict(path=str(path),offset=2,limit=1),dict(path=str(path),offset=3,limit=1)] if kind=='direct' else [dict(code='from hermes_tools import read_file\n'+f'a=read_file({str(path)!r}, offset=2, limit=1)\nb=read_file({str(path)!r}, offset=3, limit=1)\nprint(len(a["content"])+len(b["content"]))')]
                    for index,args in enumerate(argslist):
                        name='read_file' if kind=='direct' else 'execute_code'; identity=f'{kind}-{index}'
                        actual=worker.call(name,args,'native-union-controlled',identity)
                        messages.extend([dict(role='assistant',tool_calls=[dict(id=identity,function=dict(name=name,arguments=fixtures.json.dumps(args)))]),dict(role='tool',tool_call_id=identity,content=actual)])
                    result=qualify(requirement,{'/chat/source.txt':str(path)},worker.receipts,{},contract=MODE,successful_dispatches=successful_native_dispatches(messages))
                    if kind == 'direct':
                        self.assertEqual(result['status'], 'passed')
                        self.assertEqual(result['checks'][0]['covered_intervals'], [[2, 4]])
                    else:
                        # This standalone worker has no code-RPC broker. Genuine nested refusal
                        # must not produce coverage; full broker positive is qualified separately.
                        self.assertEqual(result['status'], 'failed')
                        self.assertEqual(result['checks'][0]['covered_intervals'], [])
                        self.assertEqual(fixtures.json.loads(actual)['status'], 'error')

            finally: worker.close()

if __name__ == '__main__': unittest.main()
