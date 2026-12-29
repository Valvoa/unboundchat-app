# SPDX-License-Identifier: MIT
import copy
import hashlib
import json
import os
import shlex
import subprocess
import sys
import tempfile
import time
import types
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))

import local_source_observer as observer
from local_source_qualification import (
    PDF_WITNESS_CONTRACT, qualify, successful_native_dispatches,
    validate_pdf_task_contract, validate_processing_sources,
)
from network_delivery_ack import DeliveryAcks, content_digest
from score_hermes_task import score
from tool_broker import DispatcherProxy


def tiny_pdf(text='Pinned PDF page'):
    objects = [
        b'<< /Type /Catalog /Pages 2 0 R >>',
        b'<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
        b'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 144] '
        b'/Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>',
    ]
    stream = f'BT /F1 18 Tf 36 80 Td ({text}) Tj ET'.encode()
    objects.append(b'<< /Length ' + str(len(stream)).encode() + b' >>\nstream\n'
                   + stream + b'\nendstream')
    objects.append(b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>')
    data = bytearray(b'%PDF-1.4\n')
    offsets = [0]
    for index, body in enumerate(objects, 1):
        offsets.append(len(data))
        data.extend(f'{index} 0 obj\n'.encode() + body + b'\nendobj\n')
    xref = len(data)
    data.extend(f'xref\n0 {len(objects) + 1}\n'.encode())
    data.extend(b'0000000000 65535 f \n')
    for offset in offsets[1:]:
        data.extend(f'{offset:010d} 00000 n \n'.encode())
    data.extend((f'trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\n'
                 f'startxref\n{xref}\n%%EOF\n').encode())
    return bytes(data)


class _Entry:
    def __init__(self, handler):
        self.handler = handler


class _Registry:
    def __init__(self, handler):
        self.entry = _Entry(handler)

    def get_entry(self, name):
        return self.entry if name == 'terminal' else None


class FixedTerminalPdfWitnessTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not Path('/usr/bin/pdftotext').is_file():
            raise unittest.SkipTest('/usr/bin/pdftotext is not installed')

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.real_source = Path(self.temp.name) / 'source.pdf'
        self.real_source.write_bytes(tiny_pdf())
        self.virtual = '/chat/sources/source.pdf'
        self.source_sha = hashlib.sha256(self.real_source.read_bytes()).hexdigest()
        self.utility_sha = hashlib.sha256(Path('/usr/bin/pdftotext').read_bytes()).hexdigest()
        self.contract = dict(contract_version=PDF_WITNESS_CONTRACT,
            executable_path='/usr/bin/pdftotext', executable_sha256=self.utility_sha,
            pages=[dict(path=self.virtual, source_sha256=self.source_sha,
                        first_page=1, last_page=1)])
        self.outer_args = dict(code='from hermes_tools import terminal\n'
            'value=terminal(command="pinned")\nprint(value["output"], end="")')

    def _actual_controlled_witness(self, *, mutate=False, replace=False,
                                   substitute_fifo=False, oversized=False,
                                   outer_mode='raw'):
        programs = {
            'raw': "native_result=terminal(command='pinned')\n"
                   "print(native_result['output'], end='')",
            'json': "import json\nnative_result=terminal(command='pinned')\n"
                    "print(json.dumps(native_result))",
            'hash': "import hashlib\nnative_result=terminal(command='pinned')\n"
                    "print(hashlib.sha256(native_result['output'].encode()).hexdigest())",
            'partial': "native_result=terminal(command='pinned')\n"
                       "print(native_result['output'][:-1], end='')",
        }
        self.outer_args = dict(code='from hermes_tools import terminal\n'
                               + programs[outer_mode])
        def terminal(arguments, **_):
            argv = shlex.split(arguments['command'])
            argv[argv.index(self.virtual)] = str(self.real_source)
            completed = subprocess.run(argv, capture_output=True, check=False)
            if mutate:
                self.real_source.write_bytes(tiny_pdf('Changed PDF page'))
            if replace:
                replacement = self.real_source.with_suffix('.replacement.pdf')
                replacement.write_bytes(tiny_pdf())
                os.replace(replacement, self.real_source)
            if substitute_fifo:
                self.real_source.unlink()
                os.mkfifo(self.real_source)
            output = completed.stdout.decode().strip()
            if oversized:
                output += 'x' * 50_000
            return json.dumps(dict(output=output,
                                   exit_code=completed.returncode, error=None))
        registry = _Registry(terminal)
        modules = {'tools': types.ModuleType('tools'),
                   'tools.registry': types.SimpleNamespace(registry=registry),
                   'tools.tool_output_limits': types.SimpleNamespace(
                       get_max_bytes=lambda: 50_000)}
        actual_snapshot = observer._full_snapshot
        def mapped_snapshot(path, **kwargs):
            return actual_snapshot(self.real_source if str(path) == self.virtual else path,
                                   **kwargs)
        with patch.dict(sys.modules, modules), patch.object(observer, '_full_snapshot', mapped_snapshot):
            witnesses = observer.install_pdf_terminal_witness(self.contract)
            command = '/usr/bin/pdftotext -layout -f 1 -l 1 ' + self.virtual + ' -'
            terminal_args = dict(command=command, timeout=None, workdir=None)
            with observer.dispatch_scope('execute_code', self.outer_args, 'outer-1'):
                terminal_result = registry.entry.handler(terminal_args)
            terminal_body = json.loads(terminal_result)
            outer_output = terminal_body['output']
            if outer_mode == 'json':
                outer_output = json.dumps(dict(native_result=terminal_body))
            elif outer_mode == 'hash':
                outer_output = hashlib.sha256(outer_output.encode()).hexdigest()
            elif outer_mode == 'partial':
                outer_output = outer_output[:-1]
            outer_body = dict(status='success', exit_code=0,
                output=outer_output, stdout_truncated=False,
                stdout_bytes_omitted=0)
            selected = observer.finalize_pdf_witnesses(witnesses, 'execute_code',
                self.outer_args, 'outer-1', json.dumps(outer_body))
        return selected, outer_body

    def _proof(self, witness, outer_body, *, messages=None, deliveries=None):
        dispatch = observer.native_dispatch_receipt(
            'execute_code', self.outer_args, 'outer-1', outer_body, True)
        dispatch['arguments_match_input'] = True
        calls = [dict(name='execute_code', tool_call_id='outer-1',
            native_source_dispatch_receipt=dispatch,
            fixed_terminal_pdf_witness_receipts=[witness])]
        messages = messages or [dict(role='assistant', tool_calls=[dict(id='outer-1',
            function=dict(name='execute_code', arguments=json.dumps(self.outer_args)))]),
            dict(role='tool', tool_call_id='outer-1', content=json.dumps(outer_body))]
        deliveries = deliveries if deliveries is not None else [dict(
            tool_call_id='outer-1', model_request_sequence=2, request_kind='main',
            actual_main_request_published=True,
            actual_tool_result_delivered_to_main=True,
            actual_tool_result_sha256=content_digest(json.dumps(outer_body)),
            actual_native_result_sha256=content_digest(json.dumps(outer_body)),
            complete_native_output_sha256=witness['complete_native_output_sha256'])]
        requirements = [dict(path=self.virtual, sha256=self.source_sha,
                             required_tool='pdf_read')]
        return qualify(requirements, {self.virtual: str(self.real_source)}, calls, {},
            contract=PDF_WITNESS_CONTRACT,
            successful_dispatches=successful_native_dispatches(messages),
            pdf_contract=self.contract, pdf_deliveries=deliveries)

    @staticmethod
    def _delivery_outputs(witnesses):
        return [dict(
            observation_id=observer.pdf_witness_observation_id(witness),
            source_path=witness['source_path'],
            first_page=witness['first_page'], last_page=witness['last_page'],
            native_terminal_arguments_sha256=witness[
                'native_terminal_arguments_sha256'],
            complete_native_output_sha256=witness[
                'complete_native_output_sha256'],
            complete_native_output_bytes=witness[
                'complete_native_output_bytes']) for witness in witnesses]

    def test_controlled_real_pdftotext_page_dispatch_and_complete_main_delivery(self):
        witnesses, outer = self._actual_controlled_witness()
        self.assertEqual(len(witnesses), 1)
        self.assertTrue(witnesses[0]['native_terminal_successful'])
        result = self._proof(witnesses[0], outer)
        self.assertEqual(result['status'], 'passed')
        self.assertTrue(result['checks'][0]['selected_text_layer_only'])
        self.assertFalse(result['checks'][0]['ocr_claimed'])

    def test_complete_native_page_may_be_raw_or_one_bounded_json_string_leaf(self):
        for mode, expected in [
                ('raw', 'exact_raw_outer_output'),
                ('json', 'exact_bounded_json_string_leaf')]:
            with self.subTest(mode=mode):
                witnesses, outer = self._actual_controlled_witness(outer_mode=mode)
                witness = witnesses[0]
                self.assertTrue(witness['complete_native_output_joined_to_outer_result'])
                self.assertEqual(witness['native_output_delivery_kind'], expected)
                self.assertEqual(self._proof(witness, outer)['status'], 'passed')

    def test_four_real_native_pages_share_one_outer_json_array_and_main_delivery(self):
        sources = {}
        pages = []
        for index in range(4):
            path = Path(self.temp.name) / f'page-{index}.pdf'
            path.write_bytes(tiny_pdf(f'Pinned page {index}'))
            virtual = f'/chat/sources/page-{index}.pdf'
            sources[virtual] = path
            pages.append(dict(path=virtual,
                source_sha256=hashlib.sha256(path.read_bytes()).hexdigest(),
                first_page=1, last_page=1))
        contract = dict(self.contract, pages=pages)
        def terminal(arguments, **_):
            argv = shlex.split(arguments['command'])
            virtual = argv[-2]
            argv[-2] = str(sources[virtual])
            completed = subprocess.run(argv, capture_output=True, check=False)
            return json.dumps(dict(output=completed.stdout.decode().strip(),
                exit_code=completed.returncode, error=None))
        registry = _Registry(terminal)
        modules = {'tools': types.ModuleType('tools'),
                   'tools.registry': types.SimpleNamespace(registry=registry),
                   'tools.tool_output_limits': types.SimpleNamespace(
                       get_max_bytes=lambda: 50_000)}
        actual_snapshot = observer._full_snapshot
        def mapped_snapshot(path, **kwargs):
            return actual_snapshot(sources.get(str(path), path), **kwargs)
        outer_args = dict(code='print(json.dumps(native_page_outputs))')
        with patch.dict(sys.modules, modules), patch.object(
                observer, '_full_snapshot', mapped_snapshot):
            witnesses = observer.install_pdf_terminal_witness(contract)
            results = []
            with observer.dispatch_scope('execute_code', outer_args, 'outer-batch'):
                for row in pages:
                    command = (f'/usr/bin/pdftotext -layout -f 1 -l 1 '
                               f'{row["path"]} -')
                    results.append(registry.entry.handler(dict(
                        command=command, timeout=None, workdir=None)))
            output = json.dumps([json.loads(result)['output'] for result in results])
            outer = dict(status='success', exit_code=0, output=output,
                stdout_truncated=False, stdout_bytes_omitted=0)
            selected = observer.finalize_pdf_witnesses(witnesses, 'execute_code',
                outer_args, 'outer-batch', json.dumps(outer))
        self.assertEqual(len(selected), 4)
        self.assertTrue(all(row['complete_native_output_joined_to_outer_result']
                            for row in selected))
        dispatch = observer.native_dispatch_receipt(
            'execute_code', outer_args, 'outer-batch', outer, True)
        dispatch['arguments_match_input'] = True
        call = dict(name='execute_code', tool_call_id='outer-batch',
            native_source_dispatch_receipt=dispatch,
            fixed_terminal_pdf_witness_receipts=selected)
        messages = [dict(role='assistant', tool_calls=[dict(id='outer-batch',
            function=dict(name='execute_code', arguments=json.dumps(outer_args)))]),
            dict(role='tool', tool_call_id='outer-batch', content=json.dumps(outer))]
        delivery = dict(tool_call_id='outer-batch', model_request_sequence=2,
            request_kind='main', actual_main_request_published=True,
            actual_tool_result_delivered_to_main=True,
            actual_tool_result_sha256=content_digest(json.dumps(outer)),
            actual_native_result_sha256=content_digest(json.dumps(outer)),
            complete_native_outputs=self._delivery_outputs(selected))
        requirements = [dict(path=row['path'], sha256=row['source_sha256'],
            required_tool='pdf_read') for row in pages]
        def result(receipts, *, history=messages, delivery_receipts=None, duplicate_worker_frame=False):
            changed_call = dict(call,
                fixed_terminal_pdf_witness_receipts=receipts)
            return qualify(requirements,
                {virtual: str(path) for virtual, path in sources.items()},
                [changed_call, copy.deepcopy(changed_call)] if duplicate_worker_frame else [changed_call],
                {}, contract=PDF_WITNESS_CONTRACT,
                successful_dispatches=successful_native_dispatches(history),
                pdf_contract=contract,
                pdf_deliveries=delivery_receipts if delivery_receipts is not None
                    else [dict(delivery,
                        complete_native_outputs=self._delivery_outputs(receipts))])
        self.assertEqual(result(selected)['status'], 'passed')
        self.assertEqual(result(selected, duplicate_worker_frame=True)['status'], 'failed')
        self.assertEqual(result(selected[:-1])['status'], 'failed')
        self.assertEqual(result(selected + [copy.deepcopy(selected[0])])['status'],
                         'failed')
        foreign = copy.deepcopy(selected)
        foreign[0]['actual_parent_tool_call_id'] = 'foreign-parent'
        self.assertEqual(result(foreign)['status'], 'failed')
        duplicate_frame = [messages[0], copy.deepcopy(messages[0]), messages[1]]
        self.assertEqual(result(selected, history=duplicate_frame)['status'], 'failed')

    def test_repeated_complete_page_reads_with_unique_outer_ids_pass(self):
        witnesses, outer = self._actual_controlled_witness()
        first = witnesses[0]
        second_args = dict(code=self.outer_args['code'] + '\n# honest reread')
        second = copy.deepcopy(first)
        second.update(actual_parent_tool_call_id='outer-2',
            parent_arguments_sha256=observer.arguments_sha256(second_args),
            outer_arguments_sha256=observer.arguments_sha256(second_args),
            parent_code_sha256=hashlib.sha256(
                second_args['code'].encode()).hexdigest(),
            outer_code_sha256=hashlib.sha256(
                second_args['code'].encode()).hexdigest())
        calls, messages, deliveries = [], [], []
        for identity, arguments, witness in [
                ('outer-1', self.outer_args, first),
                ('outer-2', second_args, second)]:
            dispatch = observer.native_dispatch_receipt(
                'execute_code', arguments, identity, outer, True)
            dispatch['arguments_match_input'] = True
            calls.append(dict(name='execute_code', tool_call_id=identity,
                native_source_dispatch_receipt=dispatch,
                fixed_terminal_pdf_witness_receipts=[witness]))
            messages.extend([dict(role='assistant', tool_calls=[dict(id=identity,
                function=dict(name='execute_code', arguments=json.dumps(arguments)))]),
                dict(role='tool', tool_call_id=identity, content=json.dumps(outer))])
            deliveries.append(dict(tool_call_id=identity,
                model_request_sequence=len(deliveries) + 2, request_kind='main',
                actual_main_request_published=True,
                actual_tool_result_delivered_to_main=True,
                actual_tool_result_sha256=content_digest(json.dumps(outer)),
                actual_native_result_sha256=content_digest(json.dumps(outer)),
                complete_native_outputs=self._delivery_outputs([witness])))
        result = qualify([dict(path=self.virtual, sha256=self.source_sha,
            required_tool='pdf_read')], {self.virtual: str(self.real_source)},
            calls, {}, contract=PDF_WITNESS_CONTRACT,
            successful_dispatches=successful_native_dispatches(messages),
            pdf_contract=self.contract, pdf_deliveries=deliveries)
        self.assertEqual(result['status'], 'passed')
        self.assertEqual(len(result['checks'][0]['observed_page_ranges']), 2)

    def test_printed_hash_or_cropped_native_page_cannot_become_delivery(self):
        for mode in ['hash', 'partial']:
            with self.subTest(mode=mode):
                witnesses, outer = self._actual_controlled_witness(outer_mode=mode)
                witness = witnesses[0]
                self.assertFalse(witness['complete_native_output_joined_to_outer_result'])
                self.assertFalse(witness['native_output_delivered_in_outer_result'])
                self.assertEqual(self._proof(witness, outer)['status'], 'failed')

    def test_json_delivery_is_bounded_and_requires_one_exact_leaf(self):
        text = 'complete page'
        digest = hashlib.sha256(text.encode()).hexdigest()
        size = len(text.encode())
        duplicate = json.dumps({'first': text, 'second': text})
        self.assertIsNone(observer._complete_native_output_delivery(
            duplicate, digest, size))
        deep = text
        for _ in range(10):
            deep = [deep]
        self.assertIsNone(observer._complete_native_output_delivery(
            json.dumps(deep), digest, size))
        many = json.dumps([text] + [str(index) for index in range(129)])
        self.assertIsNone(observer._complete_native_output_delivery(
            many, digest, size))

    def test_full_scorer_uses_worker_witness_and_next_main_receipt(self):
        witnesses, outer = self._actual_controlled_witness()
        witness = witnesses[0]
        dispatch = observer.native_dispatch_receipt(
            'execute_code', self.outer_args, 'outer-1', outer, True)
        dispatch['arguments_match_input'] = True
        messages = [dict(role='assistant', tool_calls=[dict(id='outer-1',
            function=dict(name='execute_code', arguments=json.dumps(self.outer_args)))]),
            dict(role='tool', tool_call_id='outer-1', content=json.dumps(outer))]
        delivery = dict(tool_call_id='outer-1', model_request_sequence=2,
            request_kind='main', actual_main_request_published=True,
            actual_tool_result_delivered_to_main=True,
            actual_tool_result_sha256=content_digest(json.dumps(outer)),
            actual_native_result_sha256=content_digest(json.dumps(outer)),
            complete_native_output_sha256=witness['complete_native_output_sha256'])
        task = dict(id='pdf-score', seed_files=[dict(path=self.virtual,
            mime_type='application/pdf', sha256=self.source_sha)],
            qualification=dict(source_status='qualified', oracle_status='qualified',
                scope='bounded_subquestion_not_whole_original',
                local_source_contract=PDF_WITNESS_CONTRACT,
                fixed_terminal_pdf_witness=self.contract),
            oracles=dict(artifacts=[], required_local_sources=[dict(path=self.virtual,
                sha256=self.source_sha, required_tool='pdf_read')]))
        protected = dict(result=dict(completed=True, failed=False, messages=messages),
            local_source_call_receipts=[dict(name='execute_code', tool_call_id='outer-1',
                native_source_dispatch_receipt=dispatch,
                fixed_terminal_pdf_witness_receipts=[witness])],
            fixed_terminal_pdf_delivery_receipts=[delivery])
        result = score(task, dict(artifact_paths={},
            seed_paths={self.virtual: str(self.real_source)}), protected,
            dict(payload=dict(status='completed')))
        self.assertEqual(result['status'], 'passed')
        self.assertEqual(result['local_source_qualification']['contract'],
                         PDF_WITNESS_CONTRACT)

    def test_delivery_tracker_only_credits_exact_next_main_body(self):
        output = 'full page body'
        raw = json.dumps(dict(status='success', exit_code=0, output=output,
            stdout_truncated=False, stdout_bytes_omitted=0))
        tracker = DeliveryAcks('trusted-fixed-terminal-pdf-witness-v1')
        tracker.record(public_call=1, tool_call_id='outer-1', raw_result=raw,
            serialized_content=raw)
        proxy = DispatcherProxy.__new__(DispatcherProxy)
        proxy.pdf_deliveries = tracker
        proxy._pdf_witness_calls = {'outer-1': dict(
            complete_native_output_sha256=hashlib.sha256(output.encode()).hexdigest())}
        proxy.pdf_delivery_receipts = []
        proxy.persisted_deliveries = proxy.dispatcher_deliveries = None
        proxy.search_deliveries = proxy.deliveries = None
        proxy.network_delivery = False
        message = dict(role='tool', tool_call_id='outer-1',
            content=raw)
        proxy.acknowledge_messages([message], model_request_sequence=2,
                                   request_kind='compression')
        self.assertEqual(proxy.pdf_delivery_receipts, [])
        proxy.acknowledge_messages([message], model_request_sequence=3,
            request_kind='main', pdf_request_published=False)
        self.assertEqual(proxy.pdf_delivery_receipts, [])
        with self.assertRaises(ValueError):
            proxy.acknowledge_messages([dict(message, content='forged')],
                model_request_sequence=3, request_kind='main')
        proxy.acknowledge_messages([message], model_request_sequence=3,
                                   request_kind='main')
        self.assertTrue(proxy.pdf_delivery_receipts[0][
            'actual_tool_result_delivered_to_main'])
        self.assertTrue(proxy.pdf_delivery_receipts[0][
            'actual_main_request_published'])

    def test_spoof_wrong_hash_argv_path_page_mutation_and_incomplete_output_fail(self):
        witnesses, outer = self._actual_controlled_witness()
        witness = witnesses[0]
        mutations = [
            ('fixed_utility_sha256', '0' * 64),
            ('native_terminal_arguments_sha256', '0' * 64),
            ('source_path', '/chat/sources/other.pdf'),
            ('first_page', 2),
            ('source_identity_after', [0, 0, 0, 0, 0]),
            ('successful_exit_code', 1),
            ('complete_native_output_sha256', '0' * 64),
            ('complete_native_output_joined_to_outer_result', False),
        ]
        for field, value in mutations:
            changed = copy.deepcopy(witness)
            changed[field] = value
            with self.subTest(field=field):
                self.assertEqual(self._proof(changed, outer)['status'], 'failed')
        stdout_only = copy.deepcopy(witness)
        stdout_only['native_terminal_successful'] = False
        self.assertEqual(self._proof(stdout_only, outer)['status'], 'failed')
        mutated, _ = self._actual_controlled_witness(mutate=True)
        self.assertFalse(mutated[0]['native_terminal_successful'])
        replaced, _ = self._actual_controlled_witness(replace=True)
        self.assertFalse(replaced[0]['native_terminal_successful'])
        oversized, _ = self._actual_controlled_witness(oversized=True)
        self.assertFalse(oversized[0]['native_terminal_successful'])
        self.assertIsNone(oversized[0]['complete_native_output_sha256'])

    def test_same_bytes_rewritten_or_replaced_after_read_fail_final_identity(self):
        original = self.real_source.read_bytes()
        witnesses, outer = self._actual_controlled_witness()
        witnessed_identity = witnesses[0]['source_identity_after']
        self.real_source.write_bytes(original)
        stat_result = self.real_source.stat()
        os.utime(self.real_source, ns=(stat_result.st_atime_ns,
                                      stat_result.st_mtime_ns + 1))
        self.assertNotEqual(observer._full_snapshot(self.real_source)['identity'],
                            witnessed_identity)
        self.assertEqual(self._proof(witnesses[0], outer)['status'], 'failed')

        self.real_source.write_bytes(original)
        witnesses, outer = self._actual_controlled_witness()
        replacement = self.real_source.with_suffix('.same-bytes.pdf')
        replacement.write_bytes(original)
        os.replace(replacement, self.real_source)
        self.assertNotEqual(observer._full_snapshot(self.real_source)['identity'],
                            witnesses[0]['source_identity_after'])
        self.assertEqual(self._proof(witnesses[0], outer)['status'], 'failed')

    def test_wrong_duplicate_parent_or_no_next_main_delivery_fail(self):
        witnesses, outer = self._actual_controlled_witness()
        witness = witnesses[0]
        duplicate_messages = [dict(role='assistant', tool_calls=[dict(id='outer-1',
            function=dict(name='execute_code', arguments=json.dumps(self.outer_args)))]),
            dict(role='assistant', tool_calls=[dict(id='outer-1',
            function=dict(name='execute_code', arguments=json.dumps(self.outer_args)))]),
            dict(role='tool', tool_call_id='outer-1', content=json.dumps(outer))]
        self.assertEqual(self._proof(witness, outer, messages=duplicate_messages)['status'], 'failed')
        self.assertEqual(self._proof(witness, outer, deliveries=[])['status'], 'failed')
        changed = copy.deepcopy(witness)
        changed['parent_code_sha256'] = '0' * 64
        self.assertEqual(self._proof(changed, outer)['status'], 'failed')

    def test_malformed_opt_in_is_rejected_before_seed_processing(self):
        seed = dict(path=self.virtual, mime_type='application/pdf', sha256=self.source_sha,
                    content_base64='not-read-by-validator')
        task = dict(seed_files=[seed], oracles=dict(required_local_sources=[dict(
            path=self.virtual, sha256=self.source_sha, required_tool='pdf_read')]),
            qualification=dict(local_source_contract=PDF_WITNESS_CONTRACT,
                               fixed_terminal_pdf_witness=self.contract))
        validate_pdf_task_contract(task)
        validate_processing_sources(task, {self.virtual: self.real_source.read_bytes()})
        for field, value in [('executable_path', '/bin/cat'),
                             ('executable_sha256', 'bad'), ('pages', []),
                             ('pages', [dict(path='/chat/source.pdf;id',
                                source_sha256=self.source_sha,
                                first_page=1, last_page=1)])]:
            invalid = copy.deepcopy(task)
            invalid['qualification']['fixed_terminal_pdf_witness'][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                validate_pdf_task_contract(invalid)

    def test_shell_unsafe_pdf_paths_are_rejected_at_admission(self):
        unsafe = [
            '/chat/source.pdf;id',
            '/chat/$(id).pdf',
            '/chat/`id`.pdf',
            '/chat/"quoted".pdf',
            "/chat/'quoted'.pdf",
            '/chat/space name.pdf',
            '/chat/tab\tname.pdf',
            '/chat/newline\nname.pdf',
        ]
        for path in unsafe:
            changed = copy.deepcopy(self.contract)
            changed['pages'][0]['path'] = path
            with self.subTest(path=repr(path)), self.assertRaises(ValueError):
                observer.validate_pdf_witness_contract(changed)

    @unittest.skipUnless(hasattr(os, 'mkfifo'), 'FIFO type checks require POSIX')
    def test_full_snapshot_refuses_fifo_and_symlink_without_blocking(self):
        fifo = Path(self.temp.name) / 'source.fifo'
        os.mkfifo(fifo)
        started = time.monotonic()
        self.assertIsNone(observer._full_snapshot(fifo))
        self.assertLess(time.monotonic() - started, 1.0)
        link = Path(self.temp.name) / 'source-link.pdf'
        link.symlink_to(self.real_source)
        self.assertIsNone(observer._full_snapshot(link))

    @unittest.skipUnless(hasattr(os, 'mkfifo'), 'FIFO type checks require POSIX')
    def test_fifo_substitution_during_dispatch_is_refused_without_hanging(self):
        started = time.monotonic()
        witnesses, _ = self._actual_controlled_witness(substitute_fifo=True)
        self.assertLess(time.monotonic() - started, 2.0)
        self.assertFalse(witnesses[0]['native_terminal_successful'])
        self.assertIsNone(witnesses[0]['source_identity_after'])

    def test_prepare_rejects_bad_pdf_contract_before_allocating_directories(self):
        from prepare_hermes_task import prepare
        task = dict(version=1, id='bad-pdf-contract', question='No dispatch.',
            seed_files=[], source_routes=[], source_receipts=[],
            oracles=dict(artifacts=[], required_local_sources=[]),
            qualification=dict(local_source_contract=PDF_WITNESS_CONTRACT,
                fixed_terminal_pdf_witness=dict(self.contract, executable_path='/bin/cat')))
        task_path = Path(self.temp.name) / 'task.json'
        task_path.write_text(json.dumps(task))
        corpus = Path(self.temp.name) / 'corpus'
        profile = Path(self.temp.name) / 'profile'
        with self.assertRaises(ValueError):
            prepare(task_path, corpus, profile, allow_local_source_reads=True)
        self.assertFalse(corpus.exists())
        self.assertFalse(profile.exists())

    def test_legacy_task_shape_does_not_gain_pdf_fields(self):
        task = dict(qualification={}, oracles=dict(required_local_sources=[]), seed_files=[])
        from local_source_qualification import validate_readback_contract
        validate_readback_contract(task)
        self.assertNotIn('fixed_terminal_pdf_witness', task['qualification'])


if __name__ == '__main__':
    unittest.main()
