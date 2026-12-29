# SPDX-License-Identifier: MIT
"""Portable controlled derivation proof; does not launch or qualify a browser."""
import importlib.util
import json
from pathlib import Path
import shutil
import tempfile
import unittest

REPOSITORY = Path(__file__).resolve().parents[2]
HELPER = REPOSITORY / 'test/helpers/research_native/captured_browser_driver_derivation.py'
spec = importlib.util.spec_from_file_location('captured_derivation', HELPER)
derivation = importlib.util.module_from_spec(spec)
spec.loader.exec_module(derivation)


class CapturedBrowserDerivationTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        templates = 'test/helpers/research_native/captured_browser_templates'
        shutil.copytree(REPOSITORY / templates, self.root / templates)
        (self.root / 'linux/browser').mkdir(parents=True)
        for name in ['driver.mjs', 'download_streams.mjs', 'tabs.mjs', 'native_actions.mjs', 'upload_transport.mjs', 'chromium.sh', 'launch.sh']:
            shutil.copyfile(REPOSITORY / 'linux/browser' / name, self.root / 'linux/browser' / name)
        self.metadata = self.root / templates / 'provenance.json'

    def test_all_variants_derive_current_source_and_keep_admission_and_staging_exact(self):
        original = (self.root / 'linux/browser/driver.mjs').read_text()
        # The complete owner enrollment and staging/input region precedes this
        # dialog fast-dispatch seam. It must remain byte-identical in each output.
        prefix = original[:original.index("  if (value.method === 'answerDialog' || value.method === 'dialogState') {")]
        for variant in ['captured', 'extras', 'download']:
            with self.subTest(variant=variant):
                body, receipt = derivation.derive(self.root, variant)
                self.assertIn(prefix, body.decode())
                self.assertEqual(receipt['production_sha256'], derivation.sha(original.encode()))
                self.assertEqual(receipt['derived_sha256'], derivation.sha(body))
                self.assertEqual(set(receipt['unchanged_siblings']), {'download_streams.mjs', 'tabs.mjs', 'native_actions.mjs', 'upload_transport.mjs', 'chromium.sh', 'launch.sh'})
                self.assertNotIn("--no-sandbox", body.decode())

    def test_dialog_instrumentation_retains_current_closing_fence_and_actual_dispatch(self):
        for variant in ['extras', 'download']:
            source = derivation.derive(self.root, variant)[0].decode()
            start = source.index("  if (value.method === 'answerDialog' || value.method === 'dialogState') {")
            end = source.index('  if (queuedCommands.length >= 32)', start)
            branch = source[start:end]
            self.assertIn('await instrumentDeclared(value); assertOpen(); return executeCommand(value.method, value.params);', branch)
            self.assertIn("if (closing) {\n    void sendError(value.id, navigationFailure('closed'));", source[:start])

    def test_all_variants_preserve_current_private_launch_and_download_admission(self):
        original = (self.root / 'linux/browser/driver.mjs').read_text()
        start = original.index("    downloadScratch = await createDownloadScratch(")
        end = original.index("    browserSession.on('Browser.downloadWillBegin'", start)
        launch_and_admission = original[start:end]
        self.assertIn("TMPDIR: '/tmp'", launch_and_admission)
        self.assertIn(".filter(([key]) => !key.startsWith('UNBOUND_BROWSER_'))", launch_and_admission)
        self.assertIn("DBUS_SESSION_BUS_ADDRESS: `unix:path=${join(nativeOwner.stage, 'no-desktop-bus')}`", launch_and_admission)
        self.assertIn('chromiumSandbox: true', launch_and_admission)
        self.assertIn('downloadsPath: downloadScratch.directory', launch_and_admission)
        self.assertIn('await NativeDownloads.open(', launch_and_admission)
        for variant in ['captured', 'extras', 'download']:
            with self.subTest(variant=variant):
                source = derivation.derive(self.root, variant)[0].decode()
                self.assertEqual(source.count(launch_and_admission), 1)

    def test_download_shutdown_observers_follow_actual_command_and_signal_fences(self):
        source = derivation.derive(self.root, 'download')[0].decode()
        self.assertIn("closing = true;\n  capturedShutdownResolve();\n  capturedAppendFileSync(capturedFixtureRoot + '/requests.jsonl', JSON.stringify({kind:'actual_native_shutdown_entered',reason:'command',command_id:id})", source)
        self.assertIn("closing = true;\n  capturedShutdownResolve();\n  capturedAppendFileSync(capturedFixtureRoot + '/requests.jsonl', JSON.stringify({kind:'actual_native_shutdown_entered',reason})", source)

    def test_both_held_variants_observe_genuine_command_and_signal_shutdown(self):
        for variant in ['download', 'extras']:
            source = derivation.derive(self.root, variant)[0].decode()
            for signature in ['function closeFromCommand(id)', 'async function shutdown(reason)']:
                self.assertIn(signature + ' {\n  if (closeStarted) return closeStarted;\n  closing = true;\n  capturedShutdownResolve();', source)

    def test_changed_production_is_refused(self):
        path = self.root / 'linux/browser/driver.mjs'
        path.write_bytes(path.read_bytes() + b'\nchanged')
        with self.assertRaisesRegex(ValueError, 'production_changed'):
            derivation.derive(self.root, 'captured')

    def test_each_unchanged_native_sibling_is_enforced(self):
        for name in ['download_streams.mjs', 'tabs.mjs', 'native_actions.mjs', 'upload_transport.mjs', 'chromium.sh', 'launch.sh']:
            path = self.root / 'linux/browser' / name
            original = path.read_bytes()
            path.write_bytes(original + b'changed')
            with self.assertRaisesRegex(ValueError, 'sibling_changed'):
                derivation.derive(self.root, 'captured')
            path.write_bytes(original)

    def test_changed_hook_is_refused(self):
        path = self.metadata.parent / 'captured_route.inc.mjs'
        path.write_bytes(path.read_bytes() + b'changed')
        with self.assertRaisesRegex(ValueError, 'hook_changed'):
            derivation.derive(self.root, 'captured')

    def test_unknown_or_ambiguous_transform_anchor_is_refused_even_after_repin(self):
        path = self.root / 'linux/browser/driver.mjs'
        original = path.read_text()
        anchor = "    await browserSession.send('Fetch.continueRequest', { requestId: event.requestId });\n    return;"
        for body in [original.replace(anchor, 'changed'), original + '\n' + anchor]:
            path.write_text(body)
            metadata = json.loads(self.metadata.read_text())
            metadata['current_derivation']['production_sha256'] = derivation.sha(body.encode())
            self.metadata.write_text(json.dumps(metadata))
            with self.assertRaisesRegex(ValueError, 'anchor_changed'):
                derivation.derive(self.root, 'captured')

    def test_variant_is_closed_set(self):
        with self.assertRaisesRegex(ValueError, 'variant'):
            derivation.derive(self.root, 'stock-fallback')

    def test_download_observer_uses_real_completed_queue_without_consuming_it(self):
        body, _ = derivation.derive(self.root, 'download')
        source = body.decode()
        start = source.index('async function instrumentDeclared(command) {')
        end = source.index('async function drainCommands() {', start)
        instrumentation = source[start:end]
        self.assertIn('downloads.completed.length', instrumentation)
        self.assertNotIn('downloads.take()', instrumentation)
        self.assertNotIn('completedDownloads', instrumentation)
        self.assertIn('await capturedShutdown;\n            assertOpen();', instrumentation)
        self.assertNotIn('holdUntil', instrumentation)


if __name__ == '__main__':
    unittest.main()
