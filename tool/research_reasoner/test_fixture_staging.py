# SPDX-License-Identifier: MIT
"""Actual campaign staging stops before backend/model startup."""
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from campaign_runner import execute

class FixtureStagingTest(unittest.TestCase):
    def test_compact_bytes_only_referenced_blobs_and_private_modes(self):
        with tempfile.TemporaryDirectory() as temporary:
            root=Path(temporary);source=root/'task.json';blobs=root/'blobs';blobs.mkdir()
            data=b'complete raw source\x00\xff';digest=hashlib.sha256(data).hexdigest()
            (blobs/digest).write_bytes(data);(blobs/'unreferenced').write_bytes(b'not staged')
            raw=json.dumps({'id':'sealed-staging','seed_files':[{'path':'/chat/test/raw','content_blob_sha256':digest,'sha256':digest}]},separators=(',',':')).encode()
            source.write_bytes(raw);destination=root/'campaign'
            row={'id':'sealed-staging','backend':'app','manifest':str(source),'sha256':hashlib.sha256(raw).hexdigest()}
            with patch('campaign_runner.owned_scope_command',side_effect=RuntimeError('stop_before_backend')),patch('campaign_runner.subprocess.Popen') as process,patch('campaign_runner.serve') as reasoner:
                with self.assertRaisesRegex(RuntimeError,'stop_before_backend'):
                    execute(row,{'command':['never-executed']},destination)
                process.assert_not_called();reasoner.assert_not_called()
            self.assertEqual((destination/'task.json').read_bytes(),raw)
            self.assertEqual({p.name for p in (destination/'blobs').iterdir()},{digest})
            self.assertEqual((destination/'blobs'/digest).read_bytes(),data)
            self.assertEqual(destination.stat().st_mode & 0o777,0o700)
            self.assertEqual((destination/'blobs').stat().st_mode & 0o777,0o700)
            self.assertEqual((destination/'task.json').stat().st_mode & 0o777,0o600)
            self.assertEqual((destination/'blobs'/digest).stat().st_mode & 0o777,0o600)

if __name__=='__main__':unittest.main()
