# SPDX-License-Identifier: MIT
"""Exact schedulable hosted selectors and strict aggregate completion check."""
import argparse
from collections import Counter
import json
from pathlib import Path

from hosted import IDS, qualified

GROUPS = {
    'admission': ['H_pair_text', 'H_guest_pair_text', 'H_title_then_text'],
    'media': ['H_file_then_text', 'H_user_media_echo', 'H_agent_file_to_app'],
    'transport': ['H_long_stream_then_next', 'H_relay_rejection_recovers',
                  'H_reconnect', 'H_restart_pending_send', 'H_wake_latency'],
    'readd': ['H_readd_qa205', 'H_readd_local_remove_qr'],
}


def inventory(groups=GROUPS):
    if Counter(case for cases in groups.values() for case in cases) != Counter(IDS):
        raise ValueError('hosted_group_inventory_mismatch')
    return [{'id': name, 'command': ['bash', 'test/cross_stack/run.sh', '--hosted',
                                   '--cases', ','.join(cases)], 'cases': cases}
            for name, cases in groups.items()]


def check_reports(reports):
    tasks = inventory()
    if len(reports) != len(tasks):
        raise ValueError('hosted_group_reports_incomplete')
    seen = set()
    for report in reports:
        rows = report.get('cases', [])
        selection = Counter(row['id'] for row in rows)
        matches = [task for task in tasks if Counter(task['cases']) == selection]
        if len(matches) != 1 or matches[0]['id'] in seen:
            raise ValueError('hosted_group_report_selection_mismatch')
        if (report.get('status') != 'PASS' or report.get('mode') != 'hosted' or
                not qualified(matches[0]['cases'], rows, report.get('failure'), report.get('cleanupErrors'))):
            raise ValueError('hosted_group_report_unqualified')
        for row in rows:
            if row['id'] == 'H_file_then_text':
                parts = row.get('parts', [])
                if (Counter(part.get('variant') for part in parts) != Counter(['document', 'png']) or
                        not qualified(['document', 'png'], [{**part, 'id': part['variant']} for part in parts])):
                    raise ValueError('hosted_group_file_variants_incomplete')
        seen.add(matches[0]['id'])
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--reports', nargs='+', type=Path,
                        help='Require one native result.json per group, in any order')
    args = parser.parse_args()
    tasks = inventory()
    if args.reports:
        check_reports([json.loads(path.read_text()) for path in args.reports])
        print('HOSTED GROUPS PASS: 4 groups; 13 cases; document/png complete')
    else:
        print(json.dumps(tasks, indent=2))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
