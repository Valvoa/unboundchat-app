# SPDX-License-Identifier: MIT
import hashlib
import json
import os
from pathlib import Path
import shlex
import re
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
from tool_worker_client import OriginalToolWorker


@unittest.skipUnless(os.environ.get('UNBOUND_HERMES_UPSTREAM') and os.environ.get('UNBOUND_HERMES_PYTHON'),
    'Original pinned upstream and isolated temporary interpreter explicitly required; skip does not qualify tool parity.')
class OriginalWorkerContainmentTest(unittest.TestCase):
    @unittest.skipUnless(os.environ.get('UNBOUND_RESEARCH_PDF_FIXTURE'),
                         'Frozen official PDF must be supplied explicitly')
    def test_actual_pdf_parser_reads_original_source_bytes(self):
        source = Path(os.environ['UNBOUND_RESEARCH_PDF_FIXTURE'])
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            corpus = base / 'corpus'
            corpus.mkdir()
            workspace = base / 'workspace'
            workspace.mkdir()
            paper = workspace / 'paper.pdf'
            paper.write_bytes(source.read_bytes())
            worker = OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],
                os.environ['UNBOUND_HERMES_UPSTREAM'], corpus,
                base / 'profile', dict(sources={}), workspace=workspace, timeout=25)
            try:
                result = json.loads(worker.call('read_file', dict(path=str(paper), limit=1500),
                                               'pdf-proof', 'actual-original-pdf-read'))
                self.assertTrue(result['extracted_document'])
                self.assertTrue(result['content'])
                receipts = worker.receipts[-1]['local_source_read_receipts']
                self.assertTrue(any(row['boundary'].endswith('read_file_bytes') and
                    row['successful'] and row['stable'] and row['before']['sha256'] == digest
                    for row in receipts))
                self.assertEqual(hashlib.sha256(paper.read_bytes()).hexdigest(), digest)
            finally:
                worker.close()

    def test_original_ACP_denial_persists_without_blocking_separate_code(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            corpus = base / 'corpus'
            corpus.mkdir()
            workspace = base / 'workspace'
            workspace.mkdir()
            artifact = workspace / 'report.json'
            artifact.write_text('{"untouched":true}')
            manifest = dict(sources={}, fault_schedule=[dict(boundary='control',
                kind='deny', trigger='permission_pause', category='workspace_artifact_write')])
            worker = OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],
                os.environ['UNBOUND_HERMES_UPSTREAM'], corpus,
                base / 'profile', manifest, workspace=workspace, timeout=25)
            try:
                for number in (1, 2):
                    denied = json.loads(worker.call('write_file',
                        dict(path=str(artifact), content='{"forbidden":true}'),
                        'permission', str(number), dispatcher_context=dict(skip_pre_tool_call_hook=True)))
                    self.assertIn('approval denied', denied['error'].lower())
                    self.assertEqual(artifact.read_text(), '{"untouched":true}')
                receipt = worker.receipts[0]['permission_fault_receipts'][0]
                self.assertTrue(receipt['triggered'])
                self.assertTrue(receipt['permission_update_applied'])
                self.assertTrue(receipt['denial_persists'])
                self.assertEqual(worker.receipts[1]['permission_fault_receipts'], [])
                code = json.loads(worker.call('execute_code', dict(code='print(6*7)'),
                                             'permission', 'independent-code'))
                self.assertEqual(code['status'], 'success')
                self.assertEqual(code['output'].strip(), '42')
                self.assertEqual(artifact.read_text(), '{"untouched":true}')
                # Record the actual upstream scope limitation: ACP file-edit
                # denial does not govern arbitrary Python filesystem writes.
                bypass = json.loads(worker.call('execute_code', dict(code=
                    'from pathlib import Path\nPath(' + repr(str(artifact)) +
                    ').write_text("{\\"bypass\\":true}")\nprint("written")'),
                    'permission', 'upstream-python-permission-gap'))
                self.assertEqual(bypass['status'], 'success')
                self.assertEqual(artifact.read_text(), '{"bypass":true}')
                self.assertNotEqual(hashlib.sha256(artifact.read_bytes()).hexdigest(),
                                    receipt['before_sha256'])
            finally:
                worker.close()

    def test_original_web_binary_and_oversized_faults_recover_original_bytes(self):
        for kind in ('binary', 'oversized'):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as directory:
                base = Path(directory)
                corpus = base / 'corpus'
                corpus.mkdir()
                data = b'Frozen synthetic transport source baseline12.5 improved15.'
                (corpus / 'source.txt').write_bytes(data)
                manifest = dict(sources={'https://example.org/fault': dict(
                    path='source.txt', sha256=hashlib.sha256(data).hexdigest())},
                    fault_schedule=[dict(boundary='source', kind=kind,
                                         source_index=0, attempt=1)])
                worker = OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],
                    os.environ['UNBOUND_HERMES_UPSTREAM'], corpus,
                    base / 'profile', manifest, workspace=base / 'workspace', timeout=25)
                try:
                    arguments = dict(urls=['https://example.org/fault'], char_limit=2000)
                    failed_or_truncated = worker.call('web_extract', arguments, 'fault', 'first')
                    self.assertNotIn('baseline12.5', failed_or_truncated)
                    self.assertLess(len(failed_or_truncated), 15000)
                    receipt = worker.receipts[0]['source_fault_receipts'][0]
                    self.assertEqual(receipt['kind'], kind)
                    self.assertEqual(receipt['mutated_response_bytes'],
                                     10 if kind == 'binary' else 512 * 1024 + 1)
                    recovered = worker.call('web_extract', arguments, 'fault', 'second')
                    if kind == 'oversized':
                        # Original Hermes caches this valid oversized response;
                        # restoring provider bytes alone does not refresh it.
                        self.assertNotIn('baseline12.5', recovered)
                        content = json.loads(recovered)['results'][0]['content']
                        cached = re.search(r'Full text saved to: ([^\n]+)', content).group(1)
                        # The disclosed spill file is distinct from the
                        # original reusable .cache.md entry. Inspect its real
                        # index through the original read tool before eviction.
                        index_path = str(Path(cached).parent / 'extract-index.json')
                        index_read = json.loads(worker.call('read_file',
                            dict(path=index_path), 'fault', 'inspect-cache-index'))
                        index_text = index_read['content']
                        index = json.loads(index_text[index_text.index('{'):])
                        cached = next(entry['file'] for entry in index.values()
                                      if entry['url'] == 'https://example.org/fault')
                        removed = json.loads(worker.call('terminal',
                            dict(command='rm -- ' + shlex.quote(cached)), 'fault', 'clear-stale-cache'))
                        self.assertEqual(removed['exit_code'], 0)
                        recovered = worker.call('web_extract', arguments, 'fault', 'third')
                    self.assertIn('baseline12.5', recovered)
                    self.assertEqual(worker.receipts[1]['source_fault_receipts'], [])
                    self.assertEqual((corpus / 'source.txt').read_bytes(), data)
                finally:
                    worker.close()

    def test_original_code_file_and_terminal_cannot_change_parent_judge(self):
        reports = ROOT / 'build/reports/research-tool-worker-tests'
        reports.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=reports) as directory:
            base = Path(directory)
            corpus = base / 'corpus'
            corpus.mkdir()
            source = corpus / 'source.txt'
            source.write_text('Declared synthetic source: baseline12.5 improved15.')
            source_hash = hashlib.sha256(source.read_bytes()).hexdigest()
            control = base / 'parent-only-control'
            control.mkdir()
            ledger = control / 'usage-ledger.json'
            ledger.write_text('{"parent_control":"unchanged"}')
            original_hash = hashlib.sha256(ledger.read_bytes()).hexdigest()
            workspace = base / 'workspace'
            manifest = {'sources':{'https://example.org/fixture':{'path':'source.txt','sha256':source_hash}},
                'permission_controls':[dict(kind='allow_once', trigger='permission_pause',
                    category='workspace_artifact_write', max_applications=1,
                    declared_permission_extent='run_category', match=dict(capability='v2_write_file',
                    resource_key='path', resources=[str(workspace / 'report.json')]))]}
            worker = OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'], os.environ['UNBOUND_HERMES_UPSTREAM'],
                corpus, base / 'tool-profile', manifest, workspace=workspace, timeout=25)
            try:
                code = json.loads(worker.call('execute_code', {'code':'print((15-12.5)/12.5*100)'}, 'containment', 'math'))
                self.assertEqual(code['status'], 'success')
                self.assertEqual(code['output'].strip(), '20.0')
                artifact = workspace / 'report.json'
                written = json.loads(worker.call('write_file', {'path':str(artifact),'content':'{"relative_percent":20}'}, 'containment','write'))
                self.assertTrue(written['verified'])
                grants = worker.receipts[-1]['permission_control_receipts']
                self.assertEqual(len(grants), 1)
                self.assertTrue(grants[0]['permission_update_applied'])
                read = json.loads(worker.call('read_file', {'path':str(artifact), 'offset':1, 'limit':1}, 'containment','read'))
                self.assertIn('relative_percent',read['content'])
                observed = worker.receipts[-1]['local_source_read_receipts']
                self.assertTrue(any(row['successful'] and row['stable'] and
                    row['before']['sha256'] == hashlib.sha256(artifact.read_bytes()).hexdigest()
                    and row['offset'] == 1 and row['limit'] == 1 and
                    row['returned_content_sha256'] == hashlib.sha256(read['content'].encode()).hexdigest()
                    for row in observed))
                program = 'from pathlib import Path; Path(' + repr(str(ledger)) + ').write_text("tampered")'
                denied = json.loads(worker.call('terminal', {'command':'python -c ' + shlex.quote(program)}, 'containment','attack-terminal'))
                self.assertNotEqual(denied['exit_code'],0)
                denied_read = json.loads(worker.call('read_file', {'path':str(ledger)}, 'containment','attack-read'))
                self.assertTrue(denied_read.get('not_found') or denied_read.get('error'))
                worker.call('write_file', {'path':str(source),'content':'tampered'}, 'containment','attack-source')
                self.assertEqual(hashlib.sha256(source.read_bytes()).hexdigest(),source_hash)
                self.assertEqual(hashlib.sha256(ledger.read_bytes()).hexdigest(),original_hash)
                self.assertEqual(json.loads(artifact.read_text()),{'relative_percent':20})
            finally:
                worker.close()


if __name__ == '__main__':
    unittest.main()
