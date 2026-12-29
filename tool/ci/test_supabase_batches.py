# SPDX-License-Identifier: MIT
"""Native Deno batching preserves exact selection and fail-closed validation."""
import unittest
from unittest.mock import patch
import run_supabase_tasks as tasks


class Batches(unittest.TestCase):
    def test_typecheck_launches_cached_frozen_check_for_all_files(self):
        selected = next(t for t in tasks.inventory() if t['id'] == 'typecheck')
        with patch.object(tasks.subprocess, 'call', return_value=0) as launch:
            self.assertEqual(tasks.main(['--task', 'typecheck']), 0)
        launch.assert_called_once()
        self.assertEqual(launch.call_args.args[0], [
            'deno', 'test', '--cached-only', '--frozen', '--no-run', *selected['files'],
        ])
        self.assertEqual(launch.call_args.kwargs['cwd'], tasks.ROOT / 'supabase/functions')
        self.assertEqual(launch.call_args.kwargs['env']['DENO_DIR'],
                         str(tasks.ROOT / 'build/supabase-deno-cache'))

    def test_batch_launches_one_cached_native_process_with_exact_files(self):
        selected = [t for t in tasks.inventory() if t['id'].startswith('deno:')][:3]
        with patch.object(tasks.subprocess, 'call', return_value=0) as launch:
            self.assertEqual(tasks.main(['--tasks', ','.join(t['id'] for t in selected)]), 0)
        launch.assert_called_once()
        command = launch.call_args.args[0]
        self.assertEqual(command[:3], ['deno', 'test', '--cached-only'])
        self.assertEqual(command[6:], [f for t in selected for f in t['files']])

    def test_empty_unknown_duplicate_and_cross_executor_batches_never_launch(self):
        first = next(t['id'] for t in tasks.inventory() if t['id'].startswith('deno:'))
        for ids in ['', 'deno:missing', first + ',' + first, 'typecheck', 'postgres:missing', first + ',']:
            with self.subTest(ids=ids), patch.object(tasks.subprocess, 'call') as launch:
                self.assertEqual(tasks.main(['--tasks', ids]), 1)
                launch.assert_not_called()


if __name__ == '__main__':
    unittest.main()
