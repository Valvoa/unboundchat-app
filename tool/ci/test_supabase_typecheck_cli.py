# SPDX-License-Identifier: MIT
"""Compatibility contract for the Supabase typecheck selector's real Deno CLI."""
import re
import subprocess
import unittest
from unittest.mock import patch

import run_supabase_tasks as tasks


class SupabaseTypecheckCliTest(unittest.TestCase):
    def test_typecheck_flags_are_supported_by_deno(self):
        with patch.object(tasks.subprocess, 'call', return_value=0) as launch:
            self.assertEqual(tasks.main(['--task', 'typecheck']), 0)
        launch.assert_called_once()
        command = launch.call_args.args[0]
        help_output = subprocess.run(
            [*command[:2], '--help'], check=True, capture_output=True, text=True,
        ).stdout
        supported_flags = set(re.findall(
            r'^ *(?:-\w, +)?(--[a-z][a-z0-9-]*)', help_output, re.MULTILINE,
        ))
        # Deno can list the long form of this alias in help.
        if '--frozen-lockfile' in supported_flags:
            supported_flags.add('--frozen')
        flags = {arg.split('=', 1)[0] for arg in command[2:] if arg.startswith('--')}
        self.assertEqual(flags - supported_flags, set(), f'Unsupported flags for {command[:2]}')
        self.assertEqual(command[:2], ['deno', 'test'])


if __name__ == '__main__':
    unittest.main()
