# SPDX-License-Identifier: MIT
"""Qualify explicit finite-source refusals through the pinned original worker."""
import argparse
import json
from pathlib import Path

from protocol import atomic_json
from tool_worker_client import OriginalToolWorker


def qualify(python, upstream, corpus, profile, workspace):
    manifest = json.loads((Path(corpus) / 'manifest.json').read_text())
    manifest['source_boundary'] = 'finite_frozen_routes'
    source_url = next(iter(manifest['sources']))
    worker = OriginalToolWorker(python, upstream, corpus, profile, manifest,
                                workspace=workspace)
    try:
        refused = worker.call('web_extract', {'urls': ['https://uncaptured.example/resource']},
                              'boundary-control', 'unknown-source')
        allowed = worker.call('web_extract', {'urls': [source_url]},
                              'boundary-control', 'known-source')
        mixed = worker.call('web_extract', {'urls': [source_url, 'https://uncaptured.example/resource']},
                            'boundary-control', 'mixed-sources')
        mixed_receipt = worker.receipts[2]
        refusal = worker.receipts[0]
        known = worker.receipts[1]
        checks = {
            'unknown_refusal_before_dns': not refusal['network_violations'],
            'typed_refusal': isinstance(refused, str) and 'source_boundary_refusal' in refused,
            'refusal_receipt': len(refusal.get('source_boundary_refusal_receipts', [])) == 1,
            'mixed_whole_call_refused': isinstance(mixed, str) and 'source_boundary_refusal' in mixed,
            'mixed_no_provider_bytes': not mixed_receipt['source_access_receipts'],
            'mixed_no_network': not mixed_receipt['network_violations'],
            'known_no_network': not known['network_violations'],
            'known_actual_provider_bytes': bool(known['source_access_receipts']) and all(
                row['baseline_provider_bytes'] and row['decoded'] for row in known['source_access_receipts']),
        }
        return dict(status='passed' if all(checks.values()) else 'failed', checks=checks,
                    model_calls=0, calls=worker.receipts)
    finally:
        worker.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ['python', 'upstream', 'corpus', 'profile', 'workspace', 'report']:
        parser.add_argument('--' + name, required=True)
    args = parser.parse_args()
    result = qualify(args.python, args.upstream, args.corpus, args.profile, args.workspace)
    atomic_json(args.report, result)
    print(json.dumps({'status': result['status'], 'checks': result['checks'], 'model_calls': 0}))
    return 0 if result['status'] == 'passed' else 1


if __name__ == '__main__':
    raise SystemExit(main())
