# SPDX-License-Identifier: MIT
"""Isolated verification of the untrusted-download / verified-cache boundary."""
import hashlib
import importlib.util
import io
import multiprocessing
from pathlib import Path
import tempfile
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).parent))

_SPEC = importlib.util.spec_from_file_location(
    'prepare_browser', Path(__file__).with_name('prepare_browser.py'))
browser = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(browser)


class CodeHelperContractTests(unittest.TestCase):
    def test_requires_both_actual_delivered_code_helpers(self):
        with tempfile.TemporaryDirectory() as temporary:
            stage = Path(temporary)
            for name in ('sandbox.mjs', 'code_process_owner.mjs'):
                (stage / name).write_text('// bundled runtime fixture')
            browser.validate_code_helpers(stage)
            for name in ('sandbox.mjs', 'code_process_owner.mjs'):
                with self.subTest(name=name):
                    helper = stage / name
                    helper.unlink()
                    with self.assertRaisesRegex(SystemExit, name):
                        browser.validate_code_helpers(stage)
                    helper.write_text('// bundled runtime fixture')


class ReviewedChromiumDeliveryTests(unittest.TestCase):
    def test_missing_reviewed_runtime_refuses_before_node_download(self):
        with tempfile.TemporaryDirectory() as temporary, \
                mock.patch.object(browser, 'ensure_node_archive') as download, \
                mock.patch.object(browser, 'load_lock', return_value={}), \
                mock.patch.object(browser, 'verify_input', side_effect=ValueError('missing reviewed payload')):
            root = Path(temporary)
            with self.assertRaisesRegex(ValueError, 'missing reviewed payload'):
                browser.prepare(root / 'output', root / 'cache', root / 'absent')
            download.assert_not_called()
            self.assertFalse((root / 'output').exists())

    def test_changed_helper_pin_refuses_before_node_download(self):
        lock = browser.load_lock()
        lock['helpers']['code_process_owner.mjs']['sha256'] = '0' * 64
        self._assert_source_mismatch_refuses_before_download(
            lock, r'^Browser helper differs from reviewed runtime lock\.$')

    def test_changed_notice_pin_refuses_before_node_download(self):
        lock = browser.load_lock()
        first_notice = next(iter(lock['notices']['files'].values()))
        first_notice['sha256'] = '0' * 64
        self._assert_source_mismatch_refuses_before_download(
            lock, r'^Reviewed Chromium notices source differs\.$')

    def _assert_source_mismatch_refuses_before_download(self, lock, message):
        with tempfile.TemporaryDirectory() as temporary, \
                mock.patch.object(browser, 'ensure_node_archive') as download, \
                mock.patch.object(browser, 'load_lock', return_value=lock), \
                mock.patch.object(browser, 'verify_input'):
            root = Path(temporary)
            output = root / 'output'
            with self.assertRaisesRegex(ValueError, message):
                browser.prepare(output, root / 'cache', root / 'absent')
            download.assert_not_called()
            self.assertFalse(output.exists())

    def test_incomplete_notices_refuse_publication(self):
        from verify_browser_runtime import load_lock
        import json
        with tempfile.TemporaryDirectory() as temporary:
            lock = Path(temporary) / 'lock.json'
            lock.write_text(json.dumps({'schema': 1, 'platform': 'linux-x64',
                                        'notices': {'complete': False}}))
            with self.assertRaisesRegex(ValueError, 'complete Chromium notices'):
                load_lock(lock)

    def test_extra_stock_payload_and_symlink_are_refused(self):
        from verify_browser_runtime import _files, _verify_files
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            executable = root / 'headless_shell'
            executable.write_bytes(b'qualified fixture')
            pin = {'bytes': executable.stat().st_size,
                   'sha256': hashlib.sha256(executable.read_bytes()).hexdigest()}
            _verify_files(root, {'headless_shell': pin}, _files(root))
            (root / 'stock-executable').write_bytes(b'unsafe fallback')
            with self.assertRaisesRegex(ValueError, 'membership'):
                _verify_files(root, {'headless_shell': pin}, _files(root))
            (root / 'stock-executable').unlink()
            (root / 'borrowed').symlink_to(executable)
            with self.assertRaisesRegex(ValueError, 'file type'):
                _files(root)

    def test_payload_tampering_refuses(self):
        from verify_browser_runtime import _files, _verify_files
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'headless_shell').write_bytes(b'tampered')
            expected = {'headless_shell': {'bytes': 8,
                        'sha256': hashlib.sha256(b'reviewed').hexdigest()}}
            with self.assertRaisesRegex(ValueError, 'bytes differ'):
                _verify_files(root, expected, _files(root))


class NodeArchiveCacheTests(unittest.TestCase):
    def test_bad_download_never_promotes_an_archive(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            cache = root / 'cache'

            def retrieve(url, target):
                Path(target).write_bytes(b'corrupt synthetic archive')

            with mock.patch.object(browser.urllib.request, 'urlretrieve', retrieve), \
                    mock.patch.object(browser.urllib.request, 'urlopen',
                                      return_value=io.BytesIO(b'corrupt synthetic archive')):
                with self.assertRaisesRegex(SystemExit, 'checksum mismatch'):
                    browser.ensure_node_archive(cache)
            self.assertFalse((cache / f'node-v{browser.NODE_VERSION}-linux-x64.tar.xz').exists())
            self.assertFalse((root / 'output').exists())

    def test_corrupt_warm_entry_redownloads_once_and_valid_cache_is_reused(self):
        content = b'synthetic verified node archive'
        with tempfile.TemporaryDirectory() as temporary, \
                mock.patch.object(browser, 'NODE_SHA256', hashlib.sha256(content).hexdigest()):
            cache = Path(temporary)
            archive = cache / f'node-v{browser.NODE_VERSION}-linux-x64.tar.xz'
            archive.write_bytes(b'corrupt warm bytes')
            with mock.patch.object(browser.urllib.request, 'urlopen',
                                   return_value=io.BytesIO(content)) as download:
                self.assertEqual(browser.ensure_node_archive(cache), archive)
                download.assert_called_once()
                self.assertEqual(download.call_args.kwargs['timeout'],
                                 browser.NODE_REQUEST_TIMEOUT_SECONDS)
            self.assertEqual(archive.read_bytes(), content)
            with mock.patch.object(browser.urllib.request, 'urlopen') as download:
                self.assertEqual(browser.ensure_node_archive(cache), archive)
                download.assert_not_called()

    def test_persistent_corruption_fails_once_and_later_attempt_can_retry(self):
        content = b'verified synthetic retry'
        with tempfile.TemporaryDirectory() as temporary, \
                mock.patch.object(browser, 'NODE_SHA256', hashlib.sha256(content).hexdigest()):
            cache = Path(temporary)
            with mock.patch.object(browser.urllib.request, 'urlopen',
                                   return_value=io.BytesIO(b'bad')) as download:
                with self.assertRaisesRegex(SystemExit, 'checksum mismatch'):
                    browser.ensure_node_archive(cache)
                download.assert_called_once()
            self.assertEqual(list(cache.glob('*.tar.xz')), [])
            self.assertEqual(list(cache.glob('*.download')), [])
            with mock.patch.object(browser.urllib.request, 'urlopen',
                                   return_value=io.BytesIO(content)) as download:
                self.assertEqual(browser.ensure_node_archive(cache).read_bytes(), content)
                download.assert_called_once()

    def test_interrupted_transfer_does_not_publish_and_removes_its_partial(self):
        class Interrupted(io.BytesIO):
            def read(self, size=-1):
                if self.tell():
                    raise ConnectionResetError('synthetic interrupted transfer')
                return super().read(size)

        with tempfile.TemporaryDirectory() as temporary:
            cache = Path(temporary)
            with mock.patch.object(browser.urllib.request, 'urlopen',
                                   return_value=Interrupted(b'partial')):
                with self.assertRaises(ConnectionResetError):
                    browser.ensure_node_archive(cache)
            self.assertEqual(list(cache.glob('*.tar.xz')), [])
            self.assertEqual(list(cache.glob('*.download')), [])

    def test_byte_and_total_transfer_budgets_refuse_before_promotion(self):
        with tempfile.TemporaryDirectory() as temporary:
            cache = Path(temporary)
            with mock.patch.object(browser, 'NODE_ARCHIVE_MAX_BYTES', 2), \
                    mock.patch.object(browser.urllib.request, 'urlopen',
                                      return_value=io.BytesIO(b'three')):
                with self.assertRaisesRegex(ValueError, 'download limit'):
                    browser.ensure_node_archive(cache)
            with mock.patch.object(browser.time, 'monotonic', side_effect=[0, 0, 121]), \
                    mock.patch.object(browser.urllib.request, 'urlopen',
                                      return_value=io.BytesIO(b'late')):
                with self.assertRaisesRegex(TimeoutError, 'deadline'):
                    browser.ensure_node_archive(cache)
            self.assertEqual(list(cache.glob('*.tar.xz')), [])
            self.assertEqual(list(cache.glob('*.download')), [])

    def test_two_process_publishers_share_one_verified_download(self):
        context = multiprocessing.get_context('fork')
        entered = context.Event()
        release = context.Event()
        count = context.Value('i', 0)
        results = context.Queue()
        content = b'one verified publication'

        class Held(io.BytesIO):
            def read(self, size=-1):
                entered.set()
                if not release.wait(5):
                    raise TimeoutError('fixture release missing')
                return super().read(size)

        def download(*args, **kwargs):
            with count.get_lock():
                count.value += 1
            return Held(content)

        def run(cache):
            try:
                results.put(browser.ensure_node_archive(cache).read_bytes())
            except BaseException as error:
                results.put(type(error).__name__)
                raise

        with tempfile.TemporaryDirectory() as temporary, \
                mock.patch.object(browser, 'NODE_SHA256', hashlib.sha256(content).hexdigest()), \
                mock.patch.object(browser.urllib.request, 'urlopen', download):
            cache = Path(temporary)
            workers = [context.Process(target=run, args=(cache,)) for _ in range(2)]
            try:
                workers[0].start()
                self.assertTrue(entered.wait(5))
                workers[1].start()
                release.set()
                for worker in workers:
                    worker.join(5)
                    self.assertEqual(worker.exitcode, 0)
                self.assertEqual([results.get(timeout=1) for _ in workers], [content, content])
                self.assertEqual(count.value, 1)
                self.assertEqual(list(cache.glob('*.download')), [])
            finally:
                release.set()
                for worker in workers:
                    if worker.pid and worker.is_alive():
                        worker.terminate()
                        worker.join(5)
                results.close()

    def test_stalled_cache_owner_times_out_without_changing_its_archive(self):
        with tempfile.TemporaryDirectory() as temporary:
            cache = Path(temporary)
            archive = cache / f'node-v{browser.NODE_VERSION}-linux-x64.tar.xz'
            archive.write_bytes(b'untouched existing bytes')
            with (cache / f'{archive.name}.lock').open('a+b') as owner:
                browser.fcntl.flock(owner.fileno(), browser.fcntl.LOCK_EX)
                with mock.patch.object(browser.time, 'monotonic', side_effect=[0, 181]), \
                        mock.patch.object(browser.time, 'sleep'), \
                        mock.patch.object(browser.urllib.request, 'urlopen') as download:
                    with self.assertRaisesRegex(TimeoutError, 'did not settle'):
                        browser.ensure_node_archive(cache)
                    download.assert_not_called()
                self.assertEqual(archive.read_bytes(), b'untouched existing bytes')


if __name__ == '__main__':
    unittest.main()
