# SPDX-License-Identifier: MIT
"""Offline Luna ingestion. Untrusted rows cannot choose code or holdout splits."""
import collections
import gzip
import hashlib
import json
from pathlib import Path
import random
import re
import shutil
import unicodedata

ROOT = Path('tool/icon_classifier/data')
WORK = ROOT / 'round4_work'
WEAK = ('ja', 'zh', 'zh_TW', 'el', 'ko', 'pl', 'hu', 'th')


def normalize(title):
    return ' '.join(unicodedata.normalize('NFKC', title).lower().split())


def classifier_identity(title):
    """Unhashed classifier words: NFC then lowercase, first 256 input scalars.

    Keep legacy normalize/row_hash unchanged: their hashes seal frozen splits.
    Word boundaries follow iconWords (Unicode letters, marks and numbers).
    """
    # Dart uses scalar lowercase (no contextual final sigma or multi-scalar
    # expansion such as Python's dotted capital I).
    normalized = ''.join(c.lower()[0] for c in unicodedata.normalize('NFC', title[:256]))
    return ' '.join(''.join(c if unicodedata.category(c)[0] in 'LMN' else ' '
                            for c in normalized).split())


def contamination_report(rows):
    training = {classifier_identity(r['title']) for r in rows if r['split'] == 'train'}
    counts = collections.Counter()
    groups = set()
    for row in rows:
        identity = classifier_identity(row['title'])
        if row['split'] != 'train' and identity in training:
            counts[row.get('cohort', 'old') + ':' + row['split']] += 1
            groups.add(identity)
    return {'holdoutRows': sum(counts.values()), 'inputGroups': len(groups),
            'byCohortAndSplit': dict(sorted(counts.items()))}


def row_hash(row):
    return hashlib.sha256(('\0'.join((row['locale'], row['key'], normalize(row['title'])))).encode()).hexdigest()


def native_fraction(title, locale):
    letters = [c for c in title if unicodedata.category(c).startswith('L')]
    def native(c):
        name = unicodedata.name(c, '')
        if locale in ('zh', 'zh_TW'):
            return name.startswith('CJK UNIFIED IDEOGRAPH') or name.startswith('CJK COMPATIBILITY IDEOGRAPH')
        if locale == 'ja':
            return name.startswith(('CJK UNIFIED IDEOGRAPH', 'CJK COMPATIBILITY IDEOGRAPH', 'HIRAGANA', 'KATAKANA'))
        return {'ko': 'HANGUL', 'el': 'GREEK', 'th': 'THAI', 'pl': 'LATIN', 'hu': 'LATIN'}[locale] in name
    return sum(native(c) for c in letters) / len(letters) if letters else 0


def invalid_reason(row, keys, locales):
    if not isinstance(row, dict):
        return 'not_object'
    if not isinstance(row.get('key'), str) or row['key'] not in keys:
        return 'key'
    if not isinstance(row.get('locale'), str) or row['locale'] not in locales:
        return 'locale'
    title = row.get('title')
    if not isinstance(title, str) or not 1 <= len(title) <= 80 or not normalize(title):
        return 'title_length_or_empty'
    if any(unicodedata.category(c) in ('Cc', 'Cf', 'Cs') for c in title):
        return 'control_character'
    if row.get('source') != 'luna':
        return 'source'
    return None


def load(path):
    with gzip.open(path, 'rt', encoding='utf-8') as stream:
        return [json.loads(line) for line in stream if line.strip()]


def save(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + '\n')


def choose_test(rows):
    """Hash-ranked strata, hash-rounded quotas: about 8%, at least one for N>=10."""
    groups = collections.defaultdict(list)
    for row in rows:
        groups[(row['locale'], row['key'])].append(row)
    hashes = []
    for pair, group in sorted(groups.items()):
        quota = len(group) * 0.08
        coin = int(hashlib.sha256(('quota\0' + '\0'.join(pair)).encode()).hexdigest()[:8], 16) / 2**32
        count = int(quota) + (coin < quota % 1)
        if len(group) >= 10:
            count = max(1, count)
        hashes.extend(row_hash(r) for r in sorted(group, key=row_hash)[:count])
    return sorted(hashes)


def main():
    WORK.mkdir(exist_ok=True)
    old_path = WORK / 'round3_titles.jsonl.gz'
    old = load(old_path if old_path.exists() else ROOT / 'titles.jsonl.gz')
    old = [r for r in old if r.get('cohort') != 'luna']
    previous = json.loads((ROOT / 'manifest.json').read_text())
    samples_path = WORK / 'round3_evaluation.json'
    samples = (json.loads(samples_path.read_text())['sampleTitles']
               if samples_path.exists() else previous['samplesRound3'])
    samples = [{k: r[k] for k in ('cohort', 'locale', 'title', 'expected')} for r in samples]
    keys = set(re.findall(r"ConversationIconEntry\(\s*'([^']+)'", Path('lib/features/chat/domain/conversation_icon_catalog.dart').read_text()))
    locales = set(re.findall(r"  '([^']+)': '[^']+',", Path('tool/icon_classifier/generate.dart').read_text().split('/// The entire')[0]))
    assert len(keys) == 394 and len(locales) == 31
    source = (Path.home() / 'icon-classifier-input/luna_titles.jsonl.gz')
    shutil.copyfile(source, ROOT / 'luna_titles.jsonl.gz')
    drops = collections.Counter()
    valid = []
    input_count = 0
    with gzip.open(ROOT / 'luna_titles.jsonl.gz', 'rt', encoding='utf-8') as stream:
        for line in stream:
            input_count += 1
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                drops['json'] += 1
                continue
            reason = invalid_reason(row, keys, locales)
            if reason:
                drops[reason] += 1
            else:
                valid.append(row)
    audit = {}
    rng = random.Random(17642)
    for locale in WEAK:
        selected = [r for r in valid if r['locale'] == locale]
        sample = rng.sample(selected, min(30, len(selected)))
        failed = [r for r in sample if native_fraction(r['title'], locale) < 0.5]
        audit[locale] = {
            'sampleRows': len(sample), 'sampleFailed': len(failed),
            'sampleFailureShare': len(failed) / len(sample),
            'allRows': len(selected),
            'allFailed': sum(native_fraction(r['title'], locale) < 0.5 for r in selected),
            'sample': [dict(r, nativeLetterShare=native_fraction(r['title'], locale)) for r in sample],
        }
    heldout = {classifier_identity(r['title']) for r in old if r['split'] in ('test', 'calibration')}
    heldout_groups = {classifier_identity(r['title']): r.get('cohort', 'old') + ':' + r['split']
                      for r in old if r['split'] in ('test', 'calibration')}
    leakage_drops = collections.Counter()
    prior = {classifier_identity(r['title']) for r in old}
    seen = set()
    luna = []
    # Hash order makes duplicate-label resolution independent of input order.
    for row in sorted(valid, key=row_hash):
        title = classifier_identity(row['title'])
        if title in heldout:
            drops['old_holdout_overlap'] += 1
            leakage_drops[heldout_groups[title]] += 1
        elif title in prior:
            drops['old_training_overlap'] += 1
        elif row['locale'] in WEAK and native_fraction(row['title'], row['locale']) < 0.5:
            drops['wrong_script'] += 1
        elif title in seen:
            drops['luna_global_duplicate'] += 1
        else:
            seen.add(title)
            luna.append({k: row[k] for k in ('locale', 'key', 'title')} | {'cohort': 'luna', 'source': 'luna'})
    hashes = choose_test(luna)
    split_path = ROOT / 'luna_test_hashes.json'
    split = {
        'version': 1, 'normalization': 'NFKC, lower-case, collapsed whitespace',
        'hash': 'SHA256(locale + NUL + key + NUL + normalized title), UTF-8',
        'rule': 'Within each locale/icon stratum, smallest row hashes; 8% hash-rounded quota; minimum 1 when N>=10',
        'hashes': hashes,
    }
    if split_path.exists() and json.loads(split_path.read_text()) != split:
        raise RuntimeError('Frozen Luna test changed; refusing to move holdout')
    save(split_path, split)
    test = set(hashes)
    for row in luna:
        row['split'] = 'test' if row_hash(row) in test else 'calibration' if int(row_hash(row)[8:16], 16) % 20 == 0 else 'train'
    all_rows = old + luna
    # Existing rows remain byte-for-byte equivalent as JSON objects.
    stage = ROOT / 'titles.jsonl.gz.partial'
    with gzip.GzipFile(filename=str(stage), mode='wb', mtime=0) as stream:
        for row in all_rows:
            stream.write((json.dumps(row, ensure_ascii=False, separators=(',', ':')) + '\n').encode())
    assert load(stage) == all_rows
    stage.replace(ROOT / 'titles.jsonl.gz')
    assert not ({classifier_identity(r['title']) for r in luna} & prior)
    counts = {l: dict(collections.Counter(r['key'] for r in all_rows if r['locale'] == l)) for l in sorted(locales)}
    save(ROOT / 'counts.json', counts)
    manifest = {
        'round': 4, 'date': '2026-10-23', 'rows': len(all_rows), 'oldRowsPreserved': len(old),
        'sources': [
            {'rounds': [2, 3], 'provider': 'OpenRouter', 'rows': len(old), 'models': ['google/gemini-2.5-flash-lite', 'openai/gpt-4.1-mini']},
            {'round': 4, 'source': 'luna', 'model': 'gpt-6-luna', 'generated': '2026-10-23', 'apiCostUsd': 0, 'inputRows': input_count, 'retainedRows': len(luna), 'sourceSha256': hashlib.sha256(source.read_bytes()).hexdigest()},
        ],
        'drops': dict(drops), 'totalDropped': sum(drops.values()),
        'leakageDropsByPriorCohortAndSplit': dict(leakage_drops),
        'classifierInputContamination': contamination_report(all_rows),
        'splits': {c: dict(collections.Counter(r['split'] for r in all_rows if r.get('cohort', 'old') == c)) for c in ('old', 'new', 'luna')},
        'weakLocaleAudit': audit,
        'scriptRule': 'At least half of Unicode letters in the expected script; allows mixed product names. Latin script cannot prove Polish/Hungarian language; Han cannot prove Chinese variant or Japanese fluency.',
        'oldTestRows': sum(r['split'] == 'test' and r.get('cohort') == 'old' for r in old),
        'oldRowsSha256': hashlib.sha256(json.dumps(old, ensure_ascii=False, sort_keys=True).encode()).hexdigest(),
        'coverageComplete': all(counts[l].get(k, 0) >= 10 for l in locales for k in keys),
        'lunaTestRows': len(hashes), 'lunaTestShare': len(hashes) / len(luna),
        'validationRule': 'Preserve old and round-3 validation; Luna validation is a 5% hash sample of non-test rows. Neither test used for tuning.',
        'samplesRound3': samples,
    }
    assert input_count == len(luna) + sum(drops.values())
    if previous.get('round') == 4:
        for field in ('selectedTrial', 'finalHyperparameters', 'bestEpoch', 'assetSha256'):
            if field in previous:
                manifest[field] = previous[field]
    save(ROOT / 'manifest.json', manifest)
    print(f'DATASET rows={len(all_rows)} luna={len(luna)} dropped={sum(drops.values())} oldHoldoutOverlap={drops["old_holdout_overlap"]} lunaTest={len(hashes)}')


if __name__ == '__main__':
    main()
