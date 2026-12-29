# SPDX-License-Identifier: MIT
"""Fixture alias byte identity guards; no model or network calls."""
import hashlib
import unittest
from prepare_hermes_task import seed_bytes

class SeedAliasesTest(unittest.TestCase):
    def test_preceding_identical_bytes(self):
        data = b'complete source\n'
        digest = hashlib.sha256(data).hexdigest()
        self.assertEqual(seed_bytes({'content_seed_path': '/chat/a/raw', 'sha256': digest}, {'/chat/a/raw': data}), data)

    def test_reject_unresolved_mixed_or_mismatched(self):
        data = b'complete source\n'
        digest = hashlib.sha256(data).hexdigest()
        base = {'content_seed_path': '/chat/a/raw', 'sha256': digest}
        for row in [dict(base, content='complete source\n'), dict(base, content_base64='YWJj'),
                    dict(base, sha256='0' * 64), dict(base, content_seed_path='/etc/passwd'),
                    dict(base, content_seed_path='/chat/a/missing'), {'content_seed_path': '/chat/a/raw'}]:
            with self.subTest(row=row), self.assertRaises(ValueError):
                seed_bytes(row, {'/chat/a/raw': data})

    def test_forward_and_self_cannot_resolve(self):
        digest = hashlib.sha256(b'complete source\n').hexdigest()
        with self.assertRaises(ValueError):
            seed_bytes({'path': '/chat/a/raw', 'content_seed_path': '/chat/a/raw', 'sha256': digest}, {})

if __name__ == '__main__':
    unittest.main()
