# SPDX-License-Identifier: MIT
"""Containment contract for the opt-in zero-inference original vision probe."""
import base64
import importlib.util
from pathlib import Path
import tempfile
import unittest

MODULE = Path(__file__).resolve().parents[1] / 'original_native_vision_qualification.py'
spec = importlib.util.spec_from_file_location('original_native_vision_qualification', MODULE)
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)


class VisionContainmentTests(unittest.TestCase):
    def test_outside_workspace_and_symlink_refused_before_read(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with self.assertRaisesRegex(ValueError, 'outside_workspace'):
                probe.authorize_image('/etc/passwd', root)
            (root / 'siemens-sg8-page5.png').symlink_to('/etc/passwd')
            with self.assertRaisesRegex(ValueError, 'symlink_denied'):
                probe.authorize_image(root / 'siemens-sg8-page5.png', root)

    def test_wrong_source_bytes_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            image = root / 'siemens-sg8-page5.png'
            image.write_bytes(b'not the captured source')
            with self.assertRaisesRegex(ValueError, 'bytes_mismatch'):
                probe.authorize_image(image, root)

    def test_capture_decodes_actual_image_and_role(self):
        data = b'complete exact image bytes'
        result = probe.image_receipts([dict(role='tool', tool_name='vision_analyze',
            content=[dict(type='image_url', image_url=dict(url='data:image/png;base64,' +
                base64.b64encode(data).decode()))])])
        self.assertEqual(result[0]['sha256'], probe.sha(data))
        self.assertEqual(result[0]['role'], 'tool')
        self.assertEqual(result[0]['bytes'], len(data))

    def test_remote_url_is_not_image_transport_proof(self):
        with self.assertRaises(ValueError):
            probe.image_receipts([dict(role='tool', content=[dict(type='image_url',
                image_url=dict(url='https://example.com/image.png'))])])


if __name__ == '__main__':
    unittest.main()
