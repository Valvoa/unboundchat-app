# SPDX-License-Identifier: MIT
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[4]
spec = importlib.util.spec_from_file_location('isolation', ROOT / 'tool/research_evaluation/isolation.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class IsolationTest(unittest.TestCase):
    def test_config_turns_off_both_anonymous_routes(self):
        with tempfile.TemporaryDirectory() as directory:
            module.write_isolated_config(directory)
            value = json.loads((Path(directory) / 'config.yaml').read_text())
            self.assertIs(value['web']['keyless_rescue'], False)
            self.assertIs(value['web']['keyless_fallback'], False)

    @unittest.skipUnless(shutil.which('bwrap') and sys.platform == 'linux', 'Linux bubblewrap required')
    def test_kernel_blocks_subprocess_and_hides_host_private_paths(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fixtures = root / 'fixtures'
            fixtures.mkdir()
            profile = root / 'profile'
            exchange = root / 'exchange'
            secret = root / 'private-do-not-mount'
            secret.write_text('synthetic sentinel')
            script = fixtures / 'proof.py'
            script.write_text('''import json, os, pathlib, socket, subprocess, sys
from isolation import assert_network_namespace
assert_network_namespace()
s=socket.socket(); s.settimeout(.1)
try:
 s.connect(('1.1.1.1',443)); blocked=False
except OSError:
 blocked=True
child=subprocess.run([sys.executable,'-c', "import socket; socket.create_connection(('1.1.1.1',443),timeout=.1)"],capture_output=True)
print(json.dumps(dict(blocked=blocked,child_blocked=child.returncode!=0,private_hidden=not pathlib.Path(sys.argv[1]).exists())))
''')
            command = module.sandbox_command(sys.executable, ROOT / 'tool/research_evaluation',
                fixtures, profile, exchange, [str(script), str(secret)])
            result = subprocess.run(command, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout), dict(blocked=True, child_blocked=True, private_hidden=True))

    def test_missing_namespace_is_rejected(self):
        from unittest.mock import patch
        with patch.dict('os.environ', {}, clear=True):
            with self.assertRaises(RuntimeError):
                module.assert_network_namespace()


if __name__ == '__main__':
    unittest.main()
