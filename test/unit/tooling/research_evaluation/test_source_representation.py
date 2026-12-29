# SPDX-License-Identifier: MIT
import hashlib
import base64
import json
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
from source_representation import source_text_v1
from prepare_hermes_task import prepare


class SourceRepresentationTest(unittest.TestCase):
    def test_numeric_conflict_and_table_values_are_not_normalized_into_answers(self):
        value = source_text_v1('<script>fabricated 99</script><nav>menu</nav><h2>Results</h2><p>Prose 41.0</p><table><tr><td>Big</td><td>41.8</td></tr></table>')
        self.assertIn('Prose 41.0', value)
        self.assertIn('Big | 41.8', value)
        self.assertNotIn('fabricated', value)
        self.assertNotIn('menu', value)

    def test_raw_bytes_and_derived_provider_hashes_are_preserved_separately(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            html = '<h2>Public source</h2><p>12.5 &amp; 15</p>'
            digest = hashlib.sha256(html.encode()).hexdigest()
            task = dict(id='synthetic', question='Read source.', qualification=dict(source_status='qualified', oracle_status='qualified', scope='bounded_subquestion_not_whole_original'),
                source_routes=[dict(url='https://example.org/', status_code=200, body=html, headers={'content-type':'text/html'})],
                source_receipts=[dict(url='https://example.org/', sha256=digest)],
                oracles=dict(artifacts=[]), hermes_provider_representation='source_text_v1')
            path = base / 'task.json'
            path.write_text(json.dumps(task))
            prepare(path, base / 'corpus', base / 'profile')
            manifest = json.loads((base / 'corpus/manifest.json').read_text())
            source = manifest['sources']['https://example.org/']
            self.assertEqual(source['captured_source_sha256'], digest)
            self.assertEqual((base / 'corpus' / source['captured_source_path']).read_text(), html)
            actual = (base / 'corpus' / source['path']).read_bytes()
            self.assertEqual(source['sha256'], hashlib.sha256(actual).hexdigest())
            self.assertEqual(actual.decode(), 'Public source\n12.5 & 15\n')
            self.assertNotEqual(source['sha256'], digest)

    def test_binary_seed_preserves_exact_bytes_and_rejects_dual_representations(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            data = b'%PDF-1.7\n\x00\xff'
            seed = dict(path='/chat/source.pdf', content_base64=base64.b64encode(data).decode())
            task = dict(id='binary', question='Read source.', qualification=dict(source_status='qualified', oracle_status='qualified', scope='bounded_subquestion_not_whole_original'),
                source_routes=[], seed_files=[seed], oracles=dict(artifacts=[]))
            path = base / 'task.json'
            path.write_text(json.dumps(task))
            prepare(path, base / 'corpus', base / 'profile')
            self.assertEqual((base / 'profile/workspace/source.pdf').read_bytes(), data)
            seed['content'] = 'different'
            path.write_text(json.dumps(task))
            with self.assertRaisesRegex(ValueError, 'exactly one'):
                prepare(path, base / 'corpus2', base / 'profile2')


if __name__ == '__main__':
    unittest.main()
