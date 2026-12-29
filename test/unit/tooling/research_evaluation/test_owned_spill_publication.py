# SPDX-License-Identifier: MIT
"""Actual local files + private seam controls; no namespace/runtime qualification."""
import hashlib
import json
from pathlib import Path
import sys
ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / "tool/research_evaluation"))
import tempfile
import unittest
import subprocess
import os
from owned_spill_publication import OwnedSpillPublication
from persisted_result_observation import read_owned


@unittest.skipUnless(hasattr(os, 'mkfifo'), 'FIFO type checks require POSIX')
class NonregularInputTests(unittest.TestCase):
    def refuse_fifo(self, function):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            os.mkfifo(root / 'registered.txt')
            script = '''import os,sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
from owned_spill_publication import read_leaf
from persisted_result_observation import read_owned
root=Path(sys.argv[2])
fd=os.open(root,os.O_RDONLY|os.O_DIRECTORY)
try:
 try:
  if sys.argv[3]=='publication': read_leaf(fd,'registered.txt',root/'registered.txt')
  else: read_owned(root/'registered.txt',root)
 except ValueError:
  print('NONREGULAR_REFUSED')
 else:
  raise AssertionError('nonregular leaf accepted')
finally:
 os.close(fd)
'''
            child = subprocess.Popen([sys.executable, '-c', script,
                str(ROOT / 'tool/research_evaluation'), str(root), function],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                stdout, stderr = child.communicate(timeout=1)
            except subprocess.TimeoutExpired:
                child.kill()
                child.communicate(timeout=1)
                self.fail('Owned FIFO open blocked before regular-file refusal')
            self.assertEqual(child.returncode, 0, stderr)
            self.assertEqual(stdout.strip(), 'NONREGULAR_REFUSED')

    def test_publication_fifo_is_refused_without_waiting_for_writer(self):
        self.refuse_fifo('publication')

    def test_persisted_result_fifo_is_refused_without_waiting_for_writer(self):
        self.refuse_fifo('persisted')


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.base = Path(self.temp.name)
        self.anchor = self.base / 'native-spill'
        self.anchor.mkdir()
        self.public = OwnedSpillPublication(self.base / 'publication', self.anchor)

    def tearDown(self):
        self.public.close_handles()
        self.temp.cleanup()

    def source(self, name='actual-2-0.txt', data=b'payload'):
        p = self.anchor / name
        p.write_bytes(data)
        _, original = read_owned(p, self.anchor)
        return p, dict(original=original)

    def test_long_unicode_json_entire_published_payload(self):
        raw = json.dumps({'content': '波' * 110000 + 'actual-tail'}, ensure_ascii=False).encode()
        p, entry = self.source(data=raw)
        self.public.publish_registered(entry, producer='web_extract')
        self.public.validate()
        delivered = (self.public.root / p.name).read_bytes()
        self.assertEqual(hashlib.sha256(delivered).digest(), hashlib.sha256(raw).digest())
        self.assertTrue(json.loads(delivered)['content'].endswith('actual-tail'))
        self.assertGreater(len(delivered), 100000)
        self.assertFalse((self.public.root / 'unregistered.txt').exists())

    def test_changed_original_invalidates_and_removes_published(self):
        p, entry = self.source()
        self.public.publish_registered(entry, producer='web_extract')
        p.write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'invalidated'):
            self.public.validate()
        self.assertFalse((self.public.root / p.name).exists())
        self.public.validate()  # prior visible failure does not poison empty publication

    def test_deleted_original_invalidates(self):
        p, entry = self.source()
        self.public.publish_registered(entry, producer='web_extract')
        p.unlink()
        with self.assertRaisesRegex(ValueError, 'invalidated'):
            self.public.validate()
        self.assertFalse((self.public.root / p.name).exists())

    def test_deleted_registered_publication_invalidates_and_can_retire(self):
        p, entry = self.source()
        self.public.publish_registered(entry, producer='web_extract')
        (self.public.root / p.name).unlink()
        with self.assertRaisesRegex(ValueError, 'registered_source_invalidated'):
            self.public.validate()
        self.assertEqual(self.public.entries, {})
        self.public.retire()
        self.assertTrue(self.public.retired)

    def test_retirement_settles_already_deleted_registered_leaf(self):
        p, entry = self.source()
        self.public.publish_registered(entry, producer='web_extract')
        (self.public.root / p.name).unlink()
        self.public.retire()
        self.assertTrue(self.public.retired)
        self.assertTrue(self.public.closed)
        self.assertEqual(self.public.entries, {})

    def test_original_symlink_invalidates(self):
        p, entry = self.source()
        self.public.publish_registered(entry, producer='web_extract')
        other = self.base / 'neighbor'
        other.write_bytes(b'payload')
        p.unlink()
        p.symlink_to(other)
        with self.assertRaisesRegex(ValueError, 'invalidated'):
            self.public.validate()

    def test_unregistered_neighbor_fails_closed(self):
        (self.public.root / 'neighbor').write_bytes(b'not registered')
        with self.assertRaisesRegex(ValueError, 'unregistered_neighbor'):
            self.public.validate()

    def test_published_symlink_invalidates(self):
        p, entry = self.source()
        self.public.publish_registered(entry, producer='web_extract')
        target = self.public.root / p.name
        target.unlink()
        target.symlink_to(p)
        with self.assertRaisesRegex(ValueError, 'invalidated'):
            self.public.validate()
        self.assertFalse(target.is_symlink())

    def test_changed_registration_refused_without_publishing(self):
        p, entry = self.source()
        p.write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'original_changed'):
            self.public.publish_registered(entry, producer='web_extract')
        self.assertEqual(list(self.public.root.iterdir()), [])

    def test_outside_anchor_refused(self):
        p = self.base / 'private-neighbor'
        p.write_bytes(b'private')
        with self.assertRaisesRegex(ValueError, 'unqualified_path'):
            self.public.publish_registered(dict(original={'path': str(p)}), producer='web_extract')

    def test_duplicate_registration_refused(self):
        _, entry = self.source()
        self.public.publish_registered(entry, producer='web_extract')
        with self.assertRaisesRegex(ValueError, 'duplicate'):
            self.public.publish_registered(entry, producer='web_extract')

    def test_retired_publication_cannot_publish_or_validate(self):
        _, entry = self.source()
        self.public.publish_registered(entry, producer='web_extract')
        self.public.retire()
        self.assertTrue(self.public.root.is_dir())
        self.assertEqual(list(self.public.root.iterdir()), [])
        with self.assertRaisesRegex(ValueError, 'retired'):
            self.public.publish_registered(entry, producer='web_extract')
        with self.assertRaisesRegex(ValueError, 'retired'):
            self.public.validate()

    def test_all_declared_producers_publish_exact_registered_bytes(self):
        from owned_spill_publication import PRODUCERS
        for producer in sorted(PRODUCERS):
            p, entry = self.source(name=producer + '.txt', data=(producer + '-output').encode())
            self.public.publish_registered(entry, producer=producer)
            self.assertEqual((self.public.root / p.name).read_bytes(), p.read_bytes())
        self.public.validate()

    def test_unknown_producer_not_inferred_from_body(self):
        _, entry = self.source(data=b'web_extract supported-looking payload')
        with self.assertRaisesRegex(ValueError, 'unknown_producer'):
            self.public.publish_registered(entry, producer='unsupported')
        self.assertEqual(list(self.public.root.iterdir()), [])

    def test_existing_publication_root_refused(self):
        with self.assertRaisesRegex(ValueError, 'existing'):
            OwnedSpillPublication(self.public.root, self.anchor)


class DirectoryLifetimeTests(unittest.TestCase):
    setUp = PublicationTests.setUp
    tearDown = PublicationTests.tearDown
    source = PublicationTests.source
    def test_root_symlink_substitution_never_deletes_neighbor(self):
        p, entry = self.source()
        self.public.publish_registered(entry, producer='web_extract')
        original = self.base / 'renamed-original'
        self.public.root.rename(original)
        unrelated = self.base / 'unrelated'
        unrelated.mkdir()
        leaf = unrelated / p.name
        leaf.write_bytes(b'unrelated-owned-data')
        self.public.root.symlink_to(unrelated, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, 'root_changed'):
            self.public.retire()
        self.assertEqual(leaf.read_bytes(), b'unrelated-owned-data')
        self.assertEqual((original / p.name).read_bytes(), b'payload')
        self.assertTrue(self.public.closed)
        self.assertFalse(self.public.retired)

    def test_root_rename_and_new_directory_refused(self):
        p, entry = self.source()
        self.public.publish_registered(entry, producer='web_extract')
        original = self.base / 'original'
        self.public.root.rename(original)
        self.public.root.mkdir()
        leaf = self.public.root / p.name
        leaf.write_bytes(b'other')
        with self.assertRaisesRegex(ValueError, 'root_changed'):
            self.public.validate()
        with self.assertRaisesRegex(ValueError, 'root_changed'):
            self.public.retire()
        self.assertEqual(leaf.read_bytes(), b'other')
        self.assertEqual((original / p.name).read_bytes(), b'payload')

    def test_anchor_replaced_same_bytes_invalidates(self):
        p, entry = self.source()
        self.public.publish_registered(entry, producer='web_extract')
        self.anchor.rename(self.base / 'former-anchor')
        self.anchor.mkdir()
        (self.anchor / p.name).write_bytes(b'payload')
        with self.assertRaisesRegex(ValueError, 'anchor_changed'):
            self.public.validate()
        self.assertFalse((self.public.root / p.name).exists())

    def test_anchor_symlink_invalidates_without_neighbor_access(self):
        p, entry = self.source()
        self.public.publish_registered(entry, producer='web_extract')
        self.anchor.rename(self.base / 'former-anchor')
        target = self.base / 'other-anchor'
        target.mkdir()
        (target / p.name).write_bytes(b'neighbor')
        self.anchor.symlink_to(target, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, 'anchor_changed'):
            self.public.validate()
        self.assertEqual((target / p.name).read_bytes(), b'neighbor')
        self.assertFalse((self.public.root / p.name).exists())

    def test_retire_unregistered_neighbor_refuses_and_closes_fds(self):
        neighbor = self.public.root / 'not-registered'
        neighbor.write_bytes(b'neighbor')
        descriptors = (self.public.root_fd, self.public.parent_fd)
        with self.assertRaisesRegex(ValueError, 'unregistered_neighbor'):
            self.public.retire()
        import os
        for descriptor in descriptors:
            with self.assertRaises(OSError):
                os.fstat(descriptor)
        self.assertEqual(neighbor.read_bytes(), b'neighbor')
        self.assertFalse(self.public.retired)


if __name__ == '__main__':
    unittest.main()
