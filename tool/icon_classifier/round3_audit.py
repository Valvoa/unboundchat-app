# SPDX-License-Identifier: MIT
"""Offline split, budget and native-script checks for the round-3 dataset."""
import collections
import hashlib
import json
from pathlib import Path
import unicodedata

import round3_generate as data


from round3_generate import native_fraction


def main():
    rows = data.load(data.ROOT / 'titles.jsonl.gz')
    seen = set()
    counts = collections.Counter()
    old = {data.row_hash(r): r for r in data.BASE + data.EXTRA}
    old_found = set()
    for row in rows:
        identity = data.identity(row['title'])
        if not identity or identity in seen:
            raise RuntimeError('Duplicate or empty row')
        seen.add(identity)
        if row.get('rowHash', data.row_hash(row)) != data.row_hash(row):
            raise RuntimeError('Row hash changed')
        counts[(row['locale'], row['key'])] += 1
        if row['cohort'] == 'old':
            source = old[data.row_hash(row)]
            if row['title'] != source['title'] or row['split'] != source['split'] or row['key'] != (source['key'] or 'chats'):
                raise RuntimeError('Old row or split changed')
            old_found.add(data.row_hash(row))
        else:
            bucket = int(data.row_hash(row)[:8], 16) % 20
            expected = 'test' if bucket == 0 else 'calibration' if bucket == 1 else 'train'
            if row['split'] != expected:
                raise RuntimeError('New hash split changed')
    if len(old_found) != len(old):
        raise RuntimeError('Old rows missing')
    minimum = min(counts[(l, k)] for l in data.LANGUAGES for k in data.CATALOG)
    audit = {}
    simplified = '国学习书车门风云电电脑网语话饭饮乐爱医药体龙马鱼鸟东业画图'
    traditional = '國學習書車門風雲電電腦網語話飯飲樂愛醫藥體龍馬魚鳥東業畫圖'
    for locale in sorted(data.WEAK):
        selected = [r for r in rows if r['locale'] == locale]
        new = [r for r in selected if r['cohort'] == 'new']
        fractions = [native_fraction(r['title'], locale) for r in new]
        low = [r for r in new if native_fraction(r['title'], locale) < 0.5]
        accent_letters = {'pl': set('ąćęłńóśźż'), 'hu': set('áéíóöőúüű')}.get(locale, set())
        audit[locale] = {
            'newRows': len(new),
            'meanNativeLetterFraction': sum(fractions) / len(fractions) if fractions else None,
            'allRowsMeanNativeLetterFraction': sum(native_fraction(r['title'], locale) for r in selected) / len(selected),
            'allRowsBelowHalfNativeScript': sum(native_fraction(r['title'], locale) < 0.5 for r in selected),
            'belowHalfNativeScript': len(low),
            'allRowsNativeAccentRows': sum(bool(set(r['title'].lower()) & accent_letters) for r in selected) if accent_letters else None,
            'allRowsOtherChineseScriptCharacters': sum(sum(c in (traditional if locale == 'zh' else simplified) for c in r['title']) for r in selected) if locale in {'zh', 'zh_TW'} else None,
            'allRowsSamplesByHash': [{'title': r['title'], 'key': r['key']} for r in sorted(selected, key=lambda r: data.row_hash(r))[:10]],
            'nativeAccentRows': sum(bool(set(r['title'].lower()) & accent_letters) for r in new) if accent_letters else None,
            'otherChineseScriptCharacters': sum(sum(c in (traditional if locale == 'zh' else simplified) for c in r['title']) for r in new) if locale in {'zh', 'zh_TW'} else None,
            'lowestScriptSamples': [{'title': r['title'], 'key': r['key']} for r in sorted(new, key=lambda r: (native_fraction(r['title'], locale), data.row_hash(r)))[:8]],
            'nativeSamplesByHash': [{'title': r['title'], 'key': r['key']} for r in sorted(new, key=lambda r: data.row_hash(r))[:12]],
        }
    data.save_json(data.ROOT / 'quality_audit.json', {
        'review': 'Unicode script and accent checks; manual reading of deterministic samples. No native-speaker fluency claim. Short product names and requested mixed-language examples may be below half native script. Chinese checks use a declared small character-pair list, not a full converter.',
        'weakLocales': audit,
        'frozenOldRows': len(old_found), 'globalUniqueRows': len(rows), 'minimumPerLocaleIcon': minimum, 'coverageComplete': minimum >= 30,
        'acceptableSetsSha256': hashlib.sha256((data.ROOT / 'acceptable_icons.json').read_bytes()).hexdigest(),
    })
    data.save_json(data.ROOT / 'counts.json', {l: {k: counts[(l, k)] for k in data.CATALOG} for l in data.LANGUAGES})
    print(f'AUDITED rows={len(rows)} oldRowsFrozen={len(old_found)} minPerIcon={minimum} locales={len(data.LANGUAGES)} coverageComplete={minimum >= 30}')


if __name__ == '__main__':
    main()
