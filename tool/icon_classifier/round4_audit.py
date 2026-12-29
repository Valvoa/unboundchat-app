# SPDX-License-Identifier: MIT
"""Audit final data without using any model predictions."""
import collections
import hashlib
import json

from round4_data import ROOT, load, normalize, row_hash, contamination_report


def main():
    rows = load(ROOT / 'titles.jsonl.gz')
    manifest = json.loads((ROOT / 'manifest.json').read_text())
    old = [r for r in rows if r.get('cohort') != 'luna']
    digest = hashlib.sha256(json.dumps(old, ensure_ascii=False, sort_keys=True).encode()).hexdigest()
    if len(old) != manifest['oldRowsPreserved'] or digest != manifest['oldRowsSha256']:
        raise RuntimeError('Prior rows or splits changed')
    by_title = collections.defaultdict(set)
    for row in rows:
        by_title[normalize(row['title'])].add(row['split'])
    if any(len(splits) > 1 for splits in by_title.values()):
        raise RuntimeError('Normalized title leaked across splits')
    luna = [r for r in rows if r.get('cohort') == 'luna']
    old_titles = {normalize(r['title']) for r in old}
    if any(normalize(r['title']) in old_titles for r in luna):
        raise RuntimeError('Luna overlaps prior data')
    hashes = json.loads((ROOT / 'luna_test_hashes.json').read_text())['hashes']
    actual = sorted(row_hash(r) for r in luna if r['split'] == 'test')
    if hashes != actual:
        raise RuntimeError('Frozen Luna test membership changed')
    groups = collections.Counter((r['locale'], r['key']) for r in luna)
    test_groups = collections.Counter((r['locale'], r['key']) for r in luna if r['split'] == 'test')
    if any(n >= 10 and not test_groups[g] for g, n in groups.items()):
        raise RuntimeError('Eligible Luna stratum missing from test')
    counts = json.loads((ROOT / 'counts.json').read_text())
    for locale, by_key in counts.items():
        if dict(collections.Counter(r['key'] for r in rows if r['locale'] == locale)) != by_key:
            raise RuntimeError('Counts do not match corpus')
    print('CLASSIFIER_INPUT_CONTAMINATION ' + json.dumps(contamination_report(rows), sort_keys=True))
    print(f'AUDITED rows={len(rows)} oldRowsFrozen={len(old)} lunaTest={len(actual)} legacyNormalizedCrossSplitLeaks=0 eligibleStrataCovered=true')


if __name__ == '__main__':
    main()
