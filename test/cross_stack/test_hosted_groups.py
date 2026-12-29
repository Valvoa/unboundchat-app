# SPDX-License-Identifier: MIT
import copy
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import tempfile
import threading
import time
import types
import unittest
from unittest.mock import patch

import hosted
from hosted_groups import GROUPS, inventory, check_reports
from test_hosted import wake_receipt


class HostedGroups(unittest.TestCase):
    def reports(self):
        reports = []
        for task in inventory():
            rows = [wake_receipt() if case == 'H_wake_latency' else
                    dict(id=case, status='passed', operationCount=1, effectCount=1,
                         reconnectCount=0, durationMs=1, accountVerifications=0,
                         guestAdmissionProofs=2) for case in task['cases']]
            for row in rows:
                if row['id'] == 'H_file_then_text':
                    row['parts'] = [{**row, 'variant': variant} for variant in ['document', 'png']]
            reports.append(dict(mode='hosted', status='PASS', cases=rows, failure=None, cleanupErrors=[]))
        return reports

    def test_inventory_matches_whole_suite_and_dart_branches(self):
        inventory()
        source = (Path(__file__).parents[1] / 'unit/services/e2e/cross_stack/hosted_test.dart').read_text()
        import re
        dart_cases = set(re.findall(r"id == '(H_[a-z_0-9]+)'", source))
        self.assertEqual(dart_cases, set(hosted.IDS))
        for task in inventory():
            self.assertEqual(task['command'][-1].split(','), task['cases'])

    def test_inventory_rejects_omission_duplicate_and_unknown(self):
        for replacement in [[], [hosted.IDS[0]], ['H_unknown']]:
            groups = {**GROUPS, 'admission': replacement}
            with self.assertRaisesRegex(ValueError, 'inventory_mismatch'):
                inventory(groups)

    def test_aggregate_requires_every_group_once_and_both_file_variants(self):
        good = self.reports()
        self.assertTrue(check_reports(good))
        bad_cases = [good[:-1], good[:-1] + [good[0]]]
        for change in ['variant', 'case', 'status', 'cleanup', 'failure']:
            bad = copy.deepcopy(good)
            if change == 'variant':
                bad[1]['cases'][0]['parts'].pop()
            elif change == 'case':
                bad[0]['cases'].pop()
            elif change == 'status':
                bad[0]['cases'][0]['status'] = 'unknown'
            elif change == 'cleanup':
                bad[0]['cleanupErrors'] = ['owned_children_left_after_shutdown']
            else:
                bad[0]['failure'] = 'hosted_timeout_unknown'
            bad_cases.append(bad)
        for bad in bad_cases:
            with self.assertRaises(ValueError):
                check_reports(bad)

    def test_simultaneous_groups_prepare_distinct_flutter_workspaces(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temporary:
            repo = Path(temporary).resolve()
            (repo / 'source/hermes_cli').mkdir(parents=True)
            (repo / 'source/hermes_cli/main.py').touch()
            (repo / 'relay/node_modules/.bin').mkdir(parents=True)
            (repo / 'relay/node_modules/.bin/wrangler').touch()
            scratch = repo / 'scratch'
            scratch.mkdir()
            parents = [repo / 'one', repo / 'two']
            for parent in parents:
                parent.mkdir()
            barrier = threading.Barrier(2)
            paths = []

            def prepare(source, destination):
                paths.append(destination)
                barrier.wait(timeout=2)
                raise RuntimeError('snapshot_test_stop')

            def execute(parent):
                now = time.monotonic()
                return hosted.run_attempt(types.SimpleNamespace(REPO=repo), types.SimpleNamespace(),
                                          ['H_pair_text'], parent, scratch, now, now + 10, 1)

            with patch.object(hosted, 'stock_paths', return_value=(repo / 'source', Path(__file__))), \
                    patch('workspace.prepare', side_effect=prepare), \
                    patch('hosted.shutil.which', return_value='/installed/tool'):
                with ThreadPoolExecutor(max_workers=2) as pool:
                    results = list(pool.map(execute, parents))
            self.assertCountEqual(paths, [parent / 'flutter' for parent in parents])
            self.assertTrue(all(row['failure'] == 'hosted_setup_failed' for row in results))
            self.assertTrue(all(row['failureType'] == 'RuntimeError' for row in results))
