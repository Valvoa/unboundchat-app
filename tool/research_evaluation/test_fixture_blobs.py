# SPDX-License-Identifier: MIT
"""Blob packaging conformance; no model, tool dispatch or network calls."""
import base64
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import fixture_blobs as blobs

class FixtureBlobsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.manifest = self.root / 'manifest.json'
        (self.root / 'blobs').mkdir()
    def tearDown(self):
        self.temp.cleanup()
    def seed(self, data=b'complete captured bytes\x00\xff', name='a'):
        digest = hashlib.sha256(data).hexdigest()
        (self.root / 'blobs' / digest).write_bytes(data)
        return {'path': '/chat/x/' + name, 'mime_type': 'application/octet-stream',
                'content_blob_sha256': digest, 'sha256': digest}
    def test_exact_bytes_copy_and_distinct_seed_identity(self):
        data = b'complete captured bytes\x00\xff'
        seed = self.seed(data)
        second = dict(seed, path='/chat/x/b')
        task = {'seed_files': [seed, second]}
        resolved = blobs.resolve_fixture_blobs(task, self.manifest)
        self.assertIn('content_blob_sha256', task['seed_files'][0])
        for row in resolved['seed_files']:
            self.assertEqual(base64.b64decode(row['content_base64']), data)
            self.assertNotIn('content_blob_sha256', row)
        self.assertNotEqual(*[row['path'] for row in resolved['seed_files']])
    def test_reject_bad_reference_and_contradictory_representation(self):
        seed = self.seed()
        for row in [dict(seed, content_blob_sha256='../host'), dict(seed, sha256='0'*64),
                    dict(seed, content='x'), dict(seed, content_base64='eA=='),
                    dict(seed, content_seed_path='/chat/x/a'), dict(seed, source_file='/etc/passwd'),
                    dict(seed, content_blob_sha256=seed['sha256'].upper())]:
            with self.subTest(row=row), self.assertRaises(ValueError):
                blobs.resolve_fixture_blobs({'seed_files': [row]}, self.manifest)
    def test_missing_changed_and_symlink_file(self):
        seed = self.seed()
        path = self.root / 'blobs' / seed['sha256']
        path.unlink()
        with self.assertRaises(OSError): blobs.resolve_fixture_blobs({'seed_files':[seed]}, self.manifest)
        path.write_bytes(b'changed')
        with self.assertRaises(ValueError): blobs.resolve_fixture_blobs({'seed_files':[seed]}, self.manifest)
        path.unlink(); target=self.root/'target';target.write_bytes(b'captured');path.symlink_to(target)
        with self.assertRaises(ValueError): blobs.resolve_fixture_blobs({'seed_files':[seed]}, self.manifest)
    def test_symlink_directory(self):
        seed=self.seed();directory=self.root/'blobs';directory.rename(self.root/'elsewhere');directory.symlink_to(self.root/'elsewhere',target_is_directory=True)
        with self.assertRaises(ValueError): blobs.resolve_fixture_blobs({'seed_files':[seed]},self.manifest)
    def test_count_and_fixed_caps(self):
        self.assertEqual(blobs.MAX_BLOB_BYTES, 8*1024*1024)
        self.assertEqual(blobs.MAX_UNIQUE_BLOB_BYTES, 32*1024*1024)
        seed=self.seed()
        with self.assertRaises(ValueError): blobs.resolve_fixture_blobs({'seed_files':[seed]*129},self.manifest)
        path=self.root/'blobs'/seed['sha256']
        with path.open('wb') as f:f.truncate(blobs.MAX_BLOB_BYTES+1)
        with self.assertRaises(ValueError): blobs.resolve_fixture_blobs({'seed_files':[seed]},self.manifest)
    def test_unique_total_and_duplicate_accounting(self):
        first=self.seed(b'abcd');second=self.seed(b'efgh','b')
        with patch.object(blobs,'MAX_BLOB_BYTES',4),patch.object(blobs,'MAX_UNIQUE_BLOB_BYTES',4):
            blobs.resolve_fixture_blobs({'seed_files':[first,dict(first,path='/chat/x/other')]},self.manifest)
            with self.assertRaises(ValueError):blobs.resolve_fixture_blobs({'seed_files':[first,second]},self.manifest)
    def test_staging_copies_only_referenced_and_rejects_symlink_destination(self):
        seed=self.seed();extra=self.seed(b'unreferenced','other');destination=self.root/'campaign'/'task.json'
        proof=blobs.copy_referenced_fixture_blobs({'seed_files':[seed]},self.manifest,destination)
        self.assertEqual(set(proof),{seed['sha256']})
        self.assertEqual({p.name for p in (destination.parent/'blobs').iterdir()},{seed['sha256']})
        self.assertFalse((destination.parent/'blobs'/extra['sha256']).exists())
        blobs.copy_referenced_fixture_blobs({'seed_files':[seed]},self.manifest,destination)
        path=destination.parent/'blobs'/seed['sha256'];path.unlink();path.symlink_to(self.root/'blobs'/seed['sha256'])
        with self.assertRaises(ValueError):blobs.copy_referenced_fixture_blobs({'seed_files':[seed]},self.manifest,destination)
    def test_trusted_anchor_canonicalizes_without_following_fixture_child_links(self):
        seed=self.seed(b'complete bytes')
        alias=self.root/'trusted-anchor';alias.symlink_to(self.root,target_is_directory=True)
        resolved=blobs.resolve_fixture_blobs({'seed_files':[seed]},alias/'manifest.json')
        self.assertEqual(base64.b64decode(resolved['seed_files'][0]['content_base64']),b'complete bytes')
    def test_compact_loader_expands_without_rewriting_manifest(self):
        seed=self.seed(b'exact bytes')
        raw=json.dumps({'seed_files':[seed]}, separators=(',',':')).encode()
        self.manifest.write_bytes(raw)
        resolved=blobs.load_fixture_manifest(self.manifest)
        self.assertEqual(base64.b64decode(resolved['seed_files'][0]['content_base64']), b'exact bytes')
        self.assertEqual(self.manifest.read_bytes(),raw)
    def test_compact_loader_retains_four_mib_guard(self):
        with self.manifest.open('wb') as f:f.truncate(4*1024*1024+1)
        with self.assertRaisesRegex(ValueError,'fixture_manifest_file_bound'):
            blobs.load_fixture_manifest(self.manifest)
    def test_no_blobs_is_nonmutating(self):
        task={'seed_files':[{'path':'/chat/x/a','content':'ordinary'}]}
        self.assertEqual(blobs.resolve_fixture_blobs(task,self.manifest),task)

if __name__=='__main__':unittest.main()
