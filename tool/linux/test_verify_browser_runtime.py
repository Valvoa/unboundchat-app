# SPDX-License-Identifier: MIT
"""Public runtime admission contracts using complete synthetic locked exports."""
from contextlib import redirect_stderr, redirect_stdout
from copy import deepcopy
import hashlib
import base64
import io
import tarfile
from unittest import mock
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).parent))
import verify_browser_runtime as runtime


class BrowserSourceInputsTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(__file__).resolve().parents[2]
        self.lock = runtime.load_lock()

    def test_reviewed_source_inputs_match(self):
        runtime.verify_source_inputs(self.root, self.lock)

    def test_changed_helper_pin_refuses(self):
        self.lock['helpers']['code_process_owner.mjs']['sha256'] = '0' * 64
        with self.assertRaisesRegex(
                ValueError, r'^Browser helper differs from reviewed runtime lock\.$'):
            runtime.verify_source_inputs(self.root, self.lock)

    def test_changed_notice_pin_refuses(self):
        first_notice = next(iter(self.lock['notices']['files'].values()))
        first_notice['sha256'] = '0' * 64
        with self.assertRaisesRegex(
                ValueError, r'^Reviewed Chromium notices source differs\.$'):
            runtime.verify_source_inputs(self.root, self.lock)

    def test_symlinked_helper_refuses_even_with_matching_bytes(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for relative in self.lock['helpers']:
                target = root / 'linux/browser' / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(self.root / 'linux/browser' / relative, target)
            helper = Path('linux/browser/code_process_owner.mjs')
            (root / helper).unlink()
            (root / helper).symlink_to(self.root / helper)
            with self.assertRaisesRegex(
                    ValueError, r'^Browser helper differs from reviewed runtime lock\.$'):
                runtime.verify_source_inputs(root, self.lock)


class BrowserRuntimeCliTests(unittest.TestCase):
    def test_check_source_prints_success(self):
        output = io.StringIO()
        with redirect_stdout(output):
            runtime.main(['--check-source'])
        self.assertEqual(
            output.getvalue(), 'Browser source inputs match the reviewed runtime lock.\n')

    def test_check_source_rejects_bad_pin_without_printing_success(self):
        lock = deepcopy(runtime.load_lock(runtime.LOCK))
        lock['helpers']['code_process_owner.mjs']['sha256'] = '0' * 64
        output = io.StringIO()
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / 'browser_runtime.json'
            path.write_text(json.dumps(lock), encoding='utf-8')
            with redirect_stdout(output), self.assertRaisesRegex(
                    ValueError, r'^Browser helper differs from reviewed runtime lock\.$'):
                runtime.main(['--check-source', '--lock', str(path)])
        self.assertEqual(output.getvalue(), '')

    def test_bundle_and_check_source_are_mutually_exclusive(self):
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as result:
            runtime.main(['--bundle', 'x', '--check-source'])
        self.assertEqual(result.exception.code, 2)

    def test_a_verification_mode_is_required(self):
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as result:
            runtime.main([])
        self.assertEqual(result.exception.code, 2)


class ReviewedRuntimeTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.export = self.root / 'export'
        self.export.mkdir()
        self.bundle = self.root / 'installed-browser'
        self.bundle.mkdir()
        self.lock_path = self.root / 'reviewed-lock.json'
        self.lock = {
            'schema': 1, 'platform': 'linux-x64',
            'upstreamCommit': '971a7443b0c9b0a9b2860529b33331b76077ec62',
            'patchedSourceSha256': hashlib.sha256(b'original response patch').hexdigest(),
            'gnArgs': 'is_debug=false\ntarget_cpu="x64"\n',
            'payload': {}, 'helpers': {},
            'notices': {'complete': True, 'files': {}},
        }
        for name, content in [('headless_shell', b'reviewed patched executable'),
                              ('resources.pak', b'bounded resource')]:
            target = self.export / name
            target.write_bytes(content)
            if name == 'headless_shell':
                target.chmod(0o755)
            self.lock['payload'][name] = self.pin(target)
            if name == 'headless_shell':
                self.lock['payload'][name]['executable'] = True
        provenance = {key: self.lock[key] for key in
                      ['upstreamCommit', 'patchedSourceSha256', 'gnArgs']}
        provenance['payload'] = {
            key: {name: pin[name] for name in ['bytes', 'sha256']}
            for key, pin in self.lock['payload'].items()}
        original = self.export / 'PROVENANCE.json'
        original.write_text(json.dumps(provenance))
        self.lock['exportProvenance'] = self.pin(original)
        for name in ['driver.mjs', 'download_streams.mjs', 'tabs.mjs', 'native_actions.mjs', 'upload_transport.mjs', 'launch.sh', 'chromium.sh']:
            target = self.bundle / name
            target.write_text('reviewed helper: ' + name)
            target.chmod(0o755 if name.endswith('.sh') else 0o644)
            self.lock['helpers'][name] = self.pin(target)
            if name.endswith('.sh'):
                self.lock['helpers'][name]['executable'] = True
        notice = self.bundle / 'notices/THIRD_PARTY_NOTICES.txt'
        notice.parent.mkdir()
        notice.write_text('Complete reviewed synthetic Chromium/third-party notices.')
        self.lock['notices']['files'][notice.relative_to(self.bundle).as_posix()] = self.pin(notice)
        self.chromium = self.bundle / 'chromium/chrome-headless-shell-linux64'
        self.chromium.parent.mkdir()
        shutil.copytree(self.export, self.chromium)
        (self.chromium / 'headless_shell').rename(self.chromium / 'chrome-headless-shell')
        archives = self.bundle / 'execution-archives'
        archives.mkdir()
        def archive(name, prefix, files):
            with tarfile.open(archives / name, 'w') as target:
                for relative, content in files.items():
                    member = tarfile.TarInfo(prefix + relative)
                    member.size = len(content)
                    member.mode = 0o755 if relative == 'bin/node' else 0o644
                    target.addfile(member, io.BytesIO(content))
        node_files = {'bin/node': b'pinned node executable', 'LICENSE': b'Node license'}
        core_files = {'package.json': json.dumps({'version': '1.63.0'}).encode(),
                      'browsers.json': b'{}', 'index.js': b'pinned entry',
                      'lib/server/browser.js': b'pinned execution implementation'}
        archive('node.tar.xz', 'node-v24.21.0-linux-x64/', node_files)
        archive('playwright-core.tgz', 'package/', core_files)
        for root, files in [('runtime', node_files), ('node_modules/playwright-core', core_files)]:
            for relative, content in files.items():
                path = self.bundle / root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(content)
                path.chmod(0o755 if relative == 'bin/node' else 0o644)
        node_pin = mock.patch.object(runtime, 'NODE_SHA256', runtime.digest(archives / 'node.tar.xz'), create=True)
        core_pin = mock.patch.object(runtime, 'PLAYWRIGHT_SHA512', base64.b64encode(
            hashlib.sha512((archives / 'playwright-core.tgz').read_bytes()).digest()).decode(), create=True)
        node_pin.start()
        core_pin.start()
        self.addCleanup(node_pin.stop)
        self.addCleanup(core_pin.stop)
        self.publish_lock()

    @staticmethod
    def pin(path):
        content = path.read_bytes()
        return {'bytes': len(content), 'sha256': hashlib.sha256(content).hexdigest()}

    def publish_lock(self):
        self.lock_path.write_text(json.dumps(self.lock))
        shutil.copyfile(self.lock_path, self.bundle / 'runtime-lock.json')
        (self.bundle / 'runtime-versions.json').write_text(json.dumps({
            'browserRuntimeLockSha256': runtime.digest(self.lock_path),
            'chromiumExecutableSha256': self.lock['payload']['headless_shell']['sha256'],
        }))

    def test_complete_export_and_installed_bundle_are_admitted(self):
        lock = runtime.load_lock(self.lock_path)
        runtime.verify_input(self.export, lock)
        self.assertEqual(runtime.verify_bundle(self.bundle, self.lock_path), lock)

    def test_missing_and_corrupted_execution_dependencies_refuse(self):
        for relative in ['runtime/bin/node', 'node_modules/playwright-core/index.js',
                         'node_modules/playwright-core/lib/server/browser.js']:
            path = self.bundle / relative
            original = path.read_bytes()
            with self.subTest(relative=relative, state='missing'):
                path.unlink()
                with self.assertRaises(ValueError):
                    runtime.verify_bundle(self.bundle, self.lock_path)
            path.write_bytes(b'x' * len(original))
            path.chmod(0o755 if relative == 'runtime/bin/node' else 0o644)
            with self.subTest(relative=relative, state='corrupt'):
                with self.assertRaisesRegex(ValueError, 'bytes differ'):
                    runtime.verify_bundle(self.bundle, self.lock_path)
            path.write_bytes(original)
        shutil.rmtree(self.bundle / 'node_modules')
        with self.assertRaises(ValueError):
            runtime.verify_bundle(self.bundle, self.lock_path)

    def test_node_execute_bit_and_playwright_archive_are_required(self):
        node = self.bundle / 'runtime/bin/node'
        node.chmod(0o644)
        with self.assertRaisesRegex(ValueError, 'not executable'):
            runtime.verify_bundle(self.bundle, self.lock_path)
        node.chmod(0o755)
        core = self.bundle / 'execution-archives/playwright-core.tgz'
        core.write_bytes(b'forged playwright')
        with self.assertRaisesRegex(ValueError, 'Playwright archive checksum'):
            runtime.verify_bundle(self.bundle, self.lock_path)

    def test_execution_archive_cannot_self_authorize_corrupted_bytes(self):
        path = self.bundle / 'execution-archives/node.tar.xz'
        path.write_bytes(b'forged archive')
        with self.assertRaisesRegex(ValueError, 'Node archive checksum'):
            runtime.verify_bundle(self.bundle, self.lock_path)

    def test_execution_tree_extra_file_and_symlink_refuse(self):
        path = self.bundle / 'node_modules/playwright-core/extra.js'
        path.write_bytes(b'extra')
        with self.assertRaisesRegex(ValueError, 'membership'):
            runtime.verify_bundle(self.bundle, self.lock_path)
        path.unlink()
        path.symlink_to('index.js')
        with self.assertRaisesRegex(ValueError, 'file type'):
            runtime.verify_bundle(self.bundle, self.lock_path)

    def test_missing_or_empty_complete_notices_refuse(self):
        (self.bundle / 'notices/THIRD_PARTY_NOTICES.txt').unlink()
        with self.assertRaisesRegex(ValueError, 'notices are missing'):
            runtime.verify_bundle(self.bundle, self.lock_path)
        self.lock['notices']['files'] = {}
        self.publish_lock()
        with self.assertRaisesRegex(ValueError, 'complete Chromium notices'):
            runtime.load_lock(self.lock_path)

    def test_changed_notices_bytes_refuse_even_at_same_length(self):
        path = self.bundle / 'notices/THIRD_PARTY_NOTICES.txt'
        path.write_bytes(b'x' * path.stat().st_size)
        with self.assertRaisesRegex(ValueError, 'bytes differ'):
            runtime.verify_bundle(self.bundle, self.lock_path)

    def test_stock_executable_refuses_even_at_same_length(self):
        path = self.chromium / 'chrome-headless-shell'
        path.write_bytes(b'x' * path.stat().st_size)
        with self.assertRaisesRegex(ValueError, 'bytes differ'):
            runtime.verify_bundle(self.bundle, self.lock_path)

    def test_changed_launch_helper_refuses(self):
        path = self.bundle / 'launch.sh'
        path.write_bytes(b'x' * path.stat().st_size)
        with self.assertRaisesRegex(ValueError, 'bytes differ'):
            runtime.verify_bundle(self.bundle, self.lock_path)

    def test_changed_native_action_helper_refuses(self):
        path = self.bundle / 'native_actions.mjs'
        path.write_bytes(b'x' * path.stat().st_size)
        with self.assertRaisesRegex(ValueError, 'bytes differ'):
            runtime.verify_bundle(self.bundle, self.lock_path)

    def test_changed_upload_helper_refuses(self):
        path = self.bundle / 'upload_transport.mjs'
        path.write_bytes(b'x' * path.stat().st_size)
        with self.assertRaisesRegex(ValueError, 'bytes differ'):
            runtime.verify_bundle(self.bundle, self.lock_path)

    def test_installed_lock_cannot_self_authorize_stock_bytes(self):
        local = json.loads((self.bundle / 'runtime-lock.json').read_text())
        local['payload']['headless_shell']['sha256'] = '0' * 64
        (self.bundle / 'runtime-lock.json').write_text(json.dumps(local))
        with self.assertRaisesRegex(ValueError, 'reviewed source'):
            runtime.verify_bundle(self.bundle, self.lock_path)

    def test_source_provenance_is_independently_required(self):
        provenance = self.export / 'PROVENANCE.json'
        value = json.loads(provenance.read_text())
        value['patchedSourceSha256'] = '0' * 64
        provenance.write_text(json.dumps(value))
        self.lock['exportProvenance'] = self.pin(provenance)
        with self.assertRaisesRegex(ValueError, 'provenance mismatch'):
            runtime.verify_input(self.export, self.lock)

    def test_unreviewed_extra_payload_refuses(self):
        (self.export / 'stock-fallback').write_bytes(b'not reviewed')
        with self.assertRaisesRegex(ValueError, 'membership'):
            runtime.verify_input(self.export, self.lock)

    def test_reserved_relative_path_spellings_refuse(self):
        for name in ['.', '/absolute', '../escape', 'nested/../escape',
                     'nested/./file', 'nested//file', 'windows\\path', 'nul\0path']:
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'payload path'):
                runtime._relative(name)

    def test_symlink_directory_and_fifo_payload_refuse(self):
        executable = self.export / 'headless_shell'
        executable.unlink()
        executable.symlink_to(self.chromium / 'chrome-headless-shell')
        with self.assertRaisesRegex(ValueError, 'file type'):
            runtime.verify_input(self.export, self.lock)
        executable.unlink()
        executable.mkdir()
        with self.assertRaisesRegex(ValueError, 'membership'):
            runtime.verify_input(self.export, self.lock)
        executable.rmdir()
        os.mkfifo(executable)
        with self.assertRaisesRegex(ValueError, 'file type'):
            runtime.verify_input(self.export, self.lock)

    def test_notice_symlink_ancestor_refuses(self):
        original = self.bundle / 'notices'
        borrowed = self.root / 'borrowed-notices'
        original.rename(borrowed)
        original.symlink_to(borrowed, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, 'symlink ancestor'):
            runtime.verify_bundle(self.bundle, self.lock_path)

    def test_executable_mode_and_unsafe_special_modes_refuse(self):
        executable = self.export / 'headless_shell'
        executable.chmod(0o644)
        with self.assertRaisesRegex(ValueError, 'not executable'):
            runtime.verify_input(self.export, self.lock)
        executable.chmod(0o4755)
        with self.assertRaisesRegex(ValueError, 'Unsafe public runtime mode'):
            runtime.verify_input(self.export, self.lock)


if __name__ == '__main__':
    unittest.main()
