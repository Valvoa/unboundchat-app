# SPDX-License-Identifier: MIT
"""Require exactly one successful receipt for every frozen unit."""
import argparse
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess
import sys


def verify(plan_path, directory):
    plan_bytes = Path(plan_path).read_bytes()
    plan = json.loads(plan_bytes)
    digest = hashlib.sha256(plan_bytes).hexdigest()
    head_sha = plan.get('headSha')
    if not isinstance(head_sha, str) or not re.fullmatch('[0-9a-f]{40}', head_sha):
        raise ValueError('gate_plan_head_sha_invalid')
    expected = [unit['id'] for unit in plan['units']]
    receipts = [json.loads(path.read_text()) for path in Path(directory).rglob('*.json')]
    actual = [receipt['unit'] for receipt in receipts
              if receipt['complete'] is True and receipt['planSha256'] == digest
              and receipt.get('headSha') == head_sha]
    if (len(expected) != len(set(expected)) or len(actual) != len(set(actual))
            or set(actual) != set(expected) or len(actual) != len(receipts)):
        raise ValueError('gate_completion_manifest_mismatch')
    by_unit = {receipt['unit']: receipt for receipt in receipts}
    scenario_files = []
    scenario_pieces = 0
    for unit in plan['units']:
        if unit.get('kind') == 'static':
            if by_unit[unit['id']].get('checks') != unit['steps']:
                raise ValueError('static_check_completion_mismatch')
        if unit.get('kind') == 'static' and any(
                step.startswith('scenarios-') for step in unit['steps']):
            scenario_pieces += 1
            receipt = by_unit[unit['id']]
            files = receipt.get('scenarioFiles')
            if (not isinstance(files, list)
                    or any(not isinstance(file, str) or not file for file in files)
                    or receipt.get('scenarioEvidence') != f'{len(files)} scenario files in this batch'):
                raise ValueError('scenario_completion_evidence_invalid')
            scenario_files.extend(files)
        if unit.get('kind') != 'connector':
            continue
        tasks = unit['tasks']
        results = by_unit[unit['id']]['tasks']
        wanted = {task['id']: task for task in tasks}
        accepted = [result['id'] for result in results]
        if (len(wanted) != len(tasks) or len(accepted) != len(set(accepted))
                or set(accepted) != set(wanted)):
            raise ValueError('connector_task_completion_mismatch')
        for result in results:
            task = wanted[result['id']]
            cases = result['cases']
            if (result['selector'] != task['selector'] or not isinstance(cases, list)
                    or not cases or any(not isinstance(case, str) or not case for case in cases)
                    or len(cases) != len(set(cases))
                    or ('cases' in task and cases != task['cases'])):
                raise ValueError('connector_case_completion_mismatch')
    if scenario_pieces and (not scenario_files or len(set(scenario_files)) != len(scenario_files)):
        raise ValueError('scenario_completion_inventory_invalid')
    flaky = set()
    for unit in plan['units']:
        if unit.get('kind') != 'flutter':
            continue
        # No list is no evidence, not a clean run; a file outside the unit's plan is no evidence either.
        files = by_unit[unit['id']].get('flakyFiles')
        if not isinstance(files, list) or not set(files) <= {entry['file'] for entry in unit['files']}:
            raise ValueError('flaky_evidence_invalid')
        flaky.update(files)
    print(f'Completion verified: {len(actual)} planned units')
    return sorted(flaky)


def batch_changes(root='.'):
    """Files that differ between the tested merge commit and the branch it merges into."""
    def git(*arguments):
        done = subprocess.run(['git', '-C', str(root), *arguments], check=True, capture_output=True)
        return os.fsdecode(done.stdout)                 # not text mode: it would rewrite a carriage return

    if len(git('rev-list', '--parents', '-n', '1', 'HEAD').split()) != 3:
        raise ValueError('batch_merge_commit_missing')
    return set(git('diff', '--name-only', '--no-renames', '-z', 'HEAD^1', 'HEAD').split('\0')) - {''}


def report_flaky(flaky, changed, summary):
    """A test that needed its retry is tolerated only when this batch did not touch it. Returns the exit code."""
    own = [file for file in flaky if file in changed]
    lines = [f'Flaky test files (failed in the sharded run, passed alone): {len(flaky)}']
    lines += [f'- {file}{" (changed in this batch: RED)" if file in own else ""}' for file in flaky]
    print('\n'.join(lines))
    if flaky and summary:
        with open(summary, 'a', encoding='utf-8') as output:
            output.write('\n'.join(lines) + '\n')
    for file in own:
        print(f'::error file={file}::This batch adds or changes this test, and it passed only when run alone.')
    return 1 if own else 0


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('plan')
    parser.add_argument('receipts')
    parser.add_argument('--batch', action='store_true', help='HEAD is the merge commit of a queue batch')
    options = parser.parse_args()
    try:
        flaky_files = verify(options.plan, options.receipts)
        # Git is asked only when the answer matters: a batch without flakes never depends on it.
        changed_files = batch_changes() if options.batch and flaky_files else set()
        sys.exit(report_flaky(flaky_files, changed_files, os.environ.get('GITHUB_STEP_SUMMARY')))
    except (ValueError, KeyError, TypeError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f'Gate completion failed: {type(error).__name__}')
