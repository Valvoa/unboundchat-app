# SPDX-License-Identifier: MIT
"""Manual immutable upstream provenance/diff tool; never installs or imports code."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

BASELINE = 'aaa863f7ff2dec1821be1652b5d15ad14ecea70b'
REPOSITORY = 'https://github.com/NousResearch/hermes-agent'
FAMILIES = ('tools/', 'agent/', 'plugins/', 'skills/', 'hermes_cli/',
            'run_agent.py', 'model_tools.py', 'toolsets.py', 'LICENSE',
            'pyproject.toml', 'uv.lock', 'requirements.txt',
            'package.json', 'package-lock.json', 'pnpm-lock.yaml')


def tracked_path(path):
    return any(path.startswith(family) if family.endswith('/') else path == family
               for family in FAMILIES)


def git(checkout, *arguments):
    return subprocess.check_output(['git', '-C', str(checkout), *arguments])


def snapshot(checkout, revision):
    if not re.fullmatch('[0-9a-f]{40}', revision):
        raise ValueError('Require an immutable full lowercase commit SHA')
    resolved = git(checkout, 'rev-parse', revision + '^{commit}').decode().strip()
    if resolved != revision:
        raise ValueError('Commit resolution mismatch')
    files = {}
    for line in git(checkout, 'ls-tree', '-r', revision).decode().splitlines():
        metadata, path = line.split('\t', 1)
        mode, kind, blob = metadata.split()
        if kind != 'blob' or not tracked_path(path):
            continue
        # Partial clones must never silently fetch hundreds of missing objects.
        # Git's immutable blob identity remains provenance even before hydration.
        result = subprocess.run(['git', '-C', str(checkout), 'cat-file', 'blob', blob],
            capture_output=True, env={**os.environ, 'GIT_NO_LAZY_FETCH': '1'})
        content = result.stdout if result.returncode == 0 else None
        files[path] = dict(git_blob=blob, sha256=hashlib.sha256(content).hexdigest()
                           if content is not None else None,
                           bytes=len(content) if content is not None else None,
                           materialization='local' if content is not None else 'missing_local_blob',
                           mode=mode, source=f'{REPOSITORY}/blob/{revision}/{path}')
    return dict(repository=REPOSITORY, revision=revision, files=files)


def compare(before, after, decisions=None):
    decisions = decisions or {}
    changes = []
    for path in sorted(before['files'].keys() | after['files'].keys()):
        old, new = before['files'].get(path), after['files'].get(path)
        if old and new and old['git_blob'] == new['git_blob']:
            continue
        decision = decisions.get(path, {})
        status = decision.get('decision', 'unreviewed')
        if status not in ('accept', 'adapt', 'defer', 'unreviewed'):
            raise ValueError(f'Invalid review decision for {path}')
        if status != 'unreviewed' and not decision.get('reason'):
            raise ValueError(f'Review rationale required for {path}')
        if status in ('accept', 'adapt') and any(
                row and row.get('materialization') == 'missing_local_blob'
                for row in (old, new)):
            raise ValueError(f'Cannot adopt unmaterialized source for {path}')
        changes.append(dict(path=path, change='added' if not old else 'removed' if not new
                            else 'modified', before=old, after=new, review=decision or
                            dict(decision='unreviewed')))
    missing = sum(any(row and row.get('materialization') == 'missing_local_blob'
                      for row in (change['before'], change['after']))
                  for change in changes)
    return dict(version=1, baseline=before['revision'], candidate=after['revision'],
                changes=changes, unreviewed_count=sum(c['review']['decision'] ==
                'unreviewed' for c in changes), adoption='manual_review_required',
                unmaterialized_change_count=missing,
                changed_sources_fully_materialized=missing == 0,
                review_scope=list(FAMILIES))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--checkout', required=True)
    parser.add_argument('--candidate', required=True)
    parser.add_argument('--baseline', default=BASELINE)
    parser.add_argument('--decisions')
    parser.add_argument('--output', required=True)
    args = parser.parse_args()
    before = snapshot(args.checkout, args.baseline)
    after = snapshot(args.checkout, args.candidate)
    decisions = json.loads(Path(args.decisions).read_text()) if args.decisions else {}
    output = dict(baseline=before, candidate=after, diff=compare(before, after, decisions))
    Path(args.output).parent.mkdir(parents=True, exist_ok=True)
    Path(args.output).write_text(json.dumps(output, indent=2) + '\n')
    print(json.dumps(dict(candidate=args.candidate, changed_files=len(output['diff']['changes']),
                         unreviewed_count=output['diff']['unreviewed_count'])))


if __name__ == '__main__':
    main()
