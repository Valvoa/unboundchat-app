# SPDX-License-Identifier: MIT
"""Round-3 synthetic data only. Stdlib; network restricted to OpenRouter.

Receipts are saved before another paid request; uncertain calls retain the
full reservation across restarts. The separate round-3 ledger caps NEW spend.
"""
import concurrent.futures
import fcntl
import gzip
import hashlib
import json
import math
import os
from pathlib import Path
import re
import threading
import time
import unicodedata
import urllib.error
import urllib.request

ROOT = Path('tool/icon_classifier/data')
CAP = 5.0
SEED = 17642
WEAK = {'ja', 'zh', 'zh_TW', 'el', 'ko', 'pl', 'hu', 'th'}
LANGUAGES = dict(re.findall(r"  '([^']+)': '([^']+)',", Path('tool/icon_classifier/generate.dart').read_text().split('/// The entire')[0]))
CATALOG = dict(re.findall(r"ConversationIconEntry\(\s*'([^']+)'\s*,\s*'[^']+'\s*,\s*'([^']+)'\s*,?\s*\)", Path('lib/features/chat/domain/conversation_icon_catalog.dart').read_text()))
if len(CATALOG) != 394 or len(LANGUAGES) != 31:
    raise RuntimeError('Incomplete catalog or locale parser; no generation allowed')
LOCK = threading.Lock()
STOP = threading.Event()
LEDGER = ROOT / 'round3_cost.json'
ledger = json.loads(LEDGER.read_text()) if LEDGER.exists() else {'capUsd': CAP, 'requests': []}

class NoDatasetRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise RuntimeError('Dataset redirects refused; OpenRouter endpoint only')

def validate_ledger(value):
    if value.get('capUsd') != CAP or not isinstance(value.get('requests'), list):
        raise RuntimeError('Invalid round-3 budget ledger')
    for row in value['requests']:
        reserved, actual = row.get('reserved'), row.get('actual')
        if not isinstance(reserved, (int, float)) or not math.isfinite(reserved) or reserved <= 0:
            raise RuntimeError('Invalid cost reservation')
        if actual is not None and (not isinstance(actual, (int, float)) or not math.isfinite(actual) or not 0 <= actual <= reserved + 1e-9):
            raise RuntimeError('Invalid returned cost')
    total = sum(r['reserved'] if r['actual'] is None else r['actual'] for r in value['requests'])
    if total > CAP + 1e-9:
        raise RuntimeError('Additional USD 5 fence exceeded')

validate_ledger(ledger)

def save_json(path, value):
    stage = path.with_suffix(path.suffix + '.partial')
    stage.write_text(json.dumps(value, ensure_ascii=False, indent=2) + '\n')
    stage.replace(path)

def committed():
    return sum(r['actual'] if r['actual'] is not None else r['reserved'] for r in ledger['requests'])

def reserve(prompt, maximum, prices):
    with LOCK:
        validate_ledger(ledger)
        if not isinstance(maximum, int) or maximum <= 0 or any(not math.isfinite(p) or p < 0 for p in prices) or prices[1] <= 0:
            raise RuntimeError('Invalid reservation bound')
        cost = ((len(prompt.encode()) + 1024) * prices[0] + maximum * prices[1]) / 1e6
        if committed() + cost > CAP:
            raise RuntimeError('Additional USD 5 fence reached')
        index = len(ledger['requests'])
        ledger['requests'].append({'reserved': cost, 'actual': None})
        save_json(LEDGER, ledger)
        return index

def settle(index, usage):
    with LOCK:
        actual = usage.get('cost')
        if not isinstance(actual, (int, float)) or not 0 <= actual < float('inf'):
            raise RuntimeError('Missing cost; full reservation retained')
        row = ledger['requests'][index]
        if row['actual'] is not None:
            raise RuntimeError('Receipt already settled')
        row.update(actual=actual, promptTokens=usage.get('prompt_tokens'), completionTokens=usage.get('completion_tokens'))
        ledger['actualUsd'] = sum(r['actual'] or 0 for r in ledger['requests'])
        ledger['committedUsd'] = committed()
        save_json(LEDGER, ledger)
        if actual > row['reserved'] + 1e-9 or committed() > CAP:
            raise RuntimeError('Provider exceeded reservation')

def identity(title):
    title = unicodedata.normalize('NFC', title.lower())
    return ' '.join(''.join(c if unicodedata.category(c)[0] in 'LMN' else ' ' for c in title).split())

def row_hash(row):
    return hashlib.sha256((row['locale'] + '\0' + identity(row['title'])).encode()).hexdigest()

def load(path):
    return [json.loads(line) for line in gzip.open(path, 'rt') if line.strip()]

_existing = load(ROOT / 'titles.jsonl.gz')
if (ROOT / 'round3_base.jsonl.gz').exists():
    BASE = load(ROOT / 'round3_base.jsonl.gz')
    EXTRA = load(ROOT / 'reject_training.jsonl.gz')
else:
    BASE = [r for r in _existing if r.get('cohort') == 'old']
    EXTRA = []
EXISTING_NEW = [r for r in _existing if r.get('cohort') == 'new']

def native_fraction(title, locale):
    letters = [c for c in title if unicodedata.category(c).startswith('L')]
    if not letters:
        return 0.0
    def native(c):
        n = ord(c)
        if locale in {'zh', 'zh_TW'}:
            return 0x3400 <= n <= 0x9fff or 0x20000 <= n <= 0x3134f
        if locale == 'ja':
            return 0x3040 <= n <= 0x31ff or 0x3400 <= n <= 0x9fff
        if locale == 'ko':
            return 0x1100 <= n <= 0x11ff or 0xac00 <= n <= 0xd7af
        if locale == 'el':
            return 0x0370 <= n <= 0x03ff or 0x1f00 <= n <= 0x1fff
        if locale == 'th':
            return 0x0e00 <= n <= 0x0e7f
        return 'LATIN' in unicodedata.name(c, '')
    return sum(native(c) for c in letters) / len(letters)



def native_title_ok(row):
    locale, title = row['locale'], row['title']
    compact = locale in {'ja', 'zh', 'zh_TW', 'ko'}
    if locale in {'ja', 'zh', 'zh_TW', 'ko', 'el', 'th'} and native_fraction(title, locale) < (0.2 if compact else 0.3):
        return False
    if locale != 'en' and re.match(r'(?i)^(how to|what is|what are|why is|can i|best ways|tips for|guide to|learn to|planning a|creating a|understanding |choosing the|fixing the)', title):
        return False
    return True

TOPIC_CLUES = {}
for _row in BASE:
    if _row['locale'] == 'en' and _row['split'] == 'train' and _row['key'] is not None:
        _clues = TOPIC_CLUES.setdefault(_row['key'], [])
        if len(_clues) < 2:
            _clues.append(_row['title'])
TOPIC_CLUES['chats'] = ([r['title'] for r in EXTRA if r['locale'] == 'en'] + [r['title'] for r in BASE if r['locale'] == 'en' and r['split'] == 'train' and r.get('wasGeneric', r['key'] is None)])[:2]

def prompt_for(locale, keys, count):
    return f'''Write {count} DIFFERENT realistic short AI chat titles for EACH listed topic.
Language: {LANGUAGES[locale]} (locale {locale}). Native script is required.
Chinese zh uses simplified characters; zh_TW uses traditional. Japanese must
sound Japanese, Korean must use Hangul. Greek must use Greek script. Hungarian
and Polish must use correct native vocabulary and accents. Thai must use Thai.
A title is usually 1-6 words (or a short native phrase without spaces).
Use varied everyday intents: asking, learning, planning, fixing, comparing,
writing. Include 4 one-word subject titles, 4 natural questions, 2 mild typos,
and 2 mixed-language titles with a product name or English technical term.
The remaining titles should be clean, varied short phrases. Make the central
subject clear. Avoid filler and repetitive templates. Do NOT simply repeat the
icon name. The physical icon can stand for a broader real activity.
Examples of meaning: calculator=accounting; airplane-tilt=holidays abroad;
guitar=learning guitar; chats=greetings or vague requests with NO topic.
Each listed topic must remain distinct from its neighbouring topics.
Use EVERY listed key VERBATIM as an output key. Never rename keys or wrap the
object. Return exactly {len(keys)} keys, each with a title array. The key named
"key" is a real topic (keys and locks), not a placeholder.
No tags, emoji, numbering or explanations. Return JSON {{"key":["title",...]}}.
Topics (key: category):
{json.dumps({k: CATALOG[k] for k in keys}, ensure_ascii=False)}
English subject clues, from OLD TRAINING ROWS only. These explain the topic.
Do NOT copy these titles. Write new native-language titles with the same subject.
{json.dumps({k: TOPIC_CLUES.get(k, []) for k in keys}, ensure_ascii=False)}'''

def decode_titles(content, keys):
    try:
        value = json.loads(content)
        if isinstance(value, dict):
            return {k: value[k] for k in keys if isinstance(value.get(k), list)}
    except json.JSONDecodeError:
        # Salvage complete arrays only. The missing groups are regenerated;
        # incomplete JSON is never repaired by inventing synthetic text.
        print('dataset_decode_fallback code=incomplete_json', flush=True)
    result = {}
    decoder = json.JSONDecoder()
    for k in keys:
        match = re.search(r'"' + re.escape(k) + r'"\s*:\s*', content)
        if match:
            try:
                value, _ = decoder.raw_decode(content[match.end():])
                if isinstance(value, list):
                    result[k] = value
            except json.JSONDecodeError:
                print('dataset_group_deferred code=incomplete_array', flush=True)
                continue
    return result

def runtime_key():
    key = os.environ.get('OPENROUTER_API_KEY', '').strip()
    if not key:
        raise RuntimeError(
            'OPENROUTER_API_KEY is unavailable. Take it from '
            'your secret store, '
            'put it in the environment and run '
            'python3 -B tool/icon_classifier/round3_generate.py ... '
            'once '
            'more.'
        )
    return key


def generate(job):
    if STOP.is_set():
        return
    key = runtime_key()
    locale, keys, round_id = job
    tag = hashlib.sha256(','.join(keys).encode()).hexdigest()[:12]
    path = ROOT / 'round3_chunks' / f'{locale}-{round_id}-{tag}.json.gz'
    if path.exists():
        return
    weak = locale in WEAK
    count = 26 if round_id == 0 else 14
    prompt = prompt_for(locale, keys, count)
    maximum = min(10000, 512 + len(keys) * count * 24)
    for attempt in range(3):
        if STOP.is_set():
            return
        stronger = weak or attempt > 0
        model = 'openai/gpt-4.1-mini' if stronger else 'google/gemini-2.5-flash-lite'
        prices = (0.4, 1.6) if stronger else (0.1, 0.4)
        request_id = reserve(prompt, maximum, prices)
        try:
            body = json.dumps({'model': model, 'messages': [{'role': 'user', 'content': prompt}], 'temperature': 0.95, 'max_tokens': maximum, 'reasoning': {'effort': 'none'}, 'response_format': {'type': 'json_object'}, 'usage': {'include': True}, 'provider': {'ignore': ['google-ai-studio/flex'], 'max_price': {'prompt': prices[0], 'completion': prices[1], 'request': 0}}}).encode()
            # Runtime use only: the key is never copied to any output file.
            request = urllib.request.Request('https://openrouter.ai/api/v1/chat/completions', body, {'Authorization': 'Bearer ' + key, 'Content-Type': 'application/json'})
            with urllib.request.urlopen(request, timeout=150) as response:
                raw = response.read().decode()
            if key in raw:
                raise RuntimeError('Credential echo refused')
            result = json.loads(raw)
            settle(request_id, result['usage'])
            with LOCK:
                ledger['requests'][request_id]['resolvedModel'] = result.get('model')
                save_json(LEDGER, ledger)
            choice = result['choices'][0]
            content = choice['message'].get('content')
            if not isinstance(content, str) or not content.strip():
                raise ValueError('Missing topic')
            content = content.strip()
            titles = decode_titles(content, keys)
            if not titles:
                raise ValueError('Missing topic')
            if len(titles) != len(keys) or choice['finish_reason'] != 'stop':
                print(f'partial_batch={locale} completeTopics={len(titles)} requestedTopics={len(keys)}', flush=True)
            rows = [{'locale': locale, 'key': k, 'title': t.strip(), 'split': '', 'wasGeneric': k == 'chats', 'generator': model} for k in keys for t in titles.get(k, []) if isinstance(t, str) and 0 < len(t.strip()) <= 128]
            path.write_bytes(gzip.compress(json.dumps(rows, ensure_ascii=False).encode(), mtime=0))
            with LOCK:
                print(f'batch={locale}:{round_id}:{tag} actualUsd={ledger.get("actualUsd", 0):.6f} reservedUsd={committed():.6f}', flush=True)
            return
        except (OSError, ValueError) as error:
            # Only a type/code leaves this process, never a response or key.
            if isinstance(error, urllib.error.HTTPError) and error.code in {401, 402, 403, 404}:
                raw_error = error.read().decode(errors='replace')
                reason = 'credit_limit' if any(s in raw_error.lower() for s in ['credit', 'afford', 'balance', 'spending limit']) else 'access_or_routing'
                affordable = re.search(r'(?:afford|allowed)[^0-9]{0,30}([0-9,]+)', raw_error.lower())
                hint = affordable.group(1).replace(',', '') if affordable else 'unknown'
                STOP.set()
                print(f'provider_blocked status={error.code} reason={reason} affordableTokens={hint}; full reservation retained', flush=True)
                raise RuntimeError('Dataset provider blocked; no further requests') from None
            code = error.code if isinstance(error, urllib.error.HTTPError) else ('truncated' if str(error) == 'Truncated output' else 'missing_topic' if str(error) == 'Missing topic' else 'json_or_transport')
            print(f'retry={locale}:{attempt} type={type(error).__name__} code={code} keys={keys}', flush=True)
            if isinstance(error, urllib.error.HTTPError) and error.code == 429:
                limit_body = error.read().decode(errors='replace').lower()
                print(f'provider_rate_limited upstream={"upstream" in limit_body} daily={any(s in limit_body for s in ["per-day", "per day", "daily limit", "daily free"])}', flush=True)
                if any(s in limit_body for s in ['per-day', 'per day', 'daily limit', 'daily free']):
                    STOP.set()
                    print('provider_blocked status=429 reason=daily_limit; reservation retained', flush=True)
                    raise RuntimeError('Free daily dataset limit reached') from None
                if attempt == 2:
                    STOP.set()
                    raise RuntimeError('Dataset route rate-limited; no further requests') from None
                time.sleep(30)
            if attempt == 2:
                if not isinstance(error, ValueError):
                    STOP.set()
                    raise RuntimeError('Dataset transport retry limit; no further requests') from None
                if len(keys) > 1:
                    middle = len(keys) // 2
                    generate((locale, keys[:middle], round_id))
                    generate((locale, keys[middle:], round_id))
                    return
                print(f'group_deferred={locale}:{keys}; charged usage kept', flush=True)
                return
            time.sleep(3)

def combine():
    seen = set()
    rows = []
    counts = {}
    old_hashes = []
    reserved_probes = {identity(t) for t in ['Бухгалтерия', 'Vacation in Rome', 'Aprender a tocar la guitarra', 'Recettes de pizza maison']}
    rejected_language = set()
    for source in [BASE, EXTRA]:
        for original in source:
            row = dict(original)
            token = identity(row['title'])
            if token in seen:
                raise RuntimeError('Baseline duplicate')
            seen.add(token)
            row['wasGeneric'] = row.get('wasGeneric', row['key'] is None)
            row['key'] = row['key'] or 'chats'
            row['rowHash'] = row_hash(row)
            row['cohort'] = 'old'
            if row['split'] == 'test':
                old_hashes.append(row['rowHash'])
            rows.append(row)
            group = (row['locale'], row['key'])
            counts[group] = counts.get(group, 0) + 1
    rejected_path = ROOT / 'round3_work/rejected_free_hashes.json'
    rejected_pairs = {(r['rowHash'], r['key']) for r in json.loads(rejected_path.read_text())} if rejected_path.exists() else set()
    chunks = [EXISTING_NEW] + [json.loads(gzip.decompress(p.read_bytes())) for p in sorted((ROOT / 'round3_chunks').glob('*.json.gz'))]
    for chunk in chunks:
        for original in chunk:
            row = dict(original)
            token = identity(row['title'])
            group = (row['locale'], row['key'])
            if token in reserved_probes:
                continue
            if (row_hash(row), row['key']) in rejected_pairs:
                continue
            if not native_title_ok(row):
                rejected_language.add((row['locale'], token))
                continue
            # Generic examples deliberately have more varied training support.
            if not token or token in seen or counts.get(group, 0) >= (240 if row['key'] == 'chats' else 40):
                continue
            seen.add(token)
            row['rowHash'] = row_hash(row)
            row['cohort'] = 'new'
            bucket = int(row['rowHash'][:8], 16) % 20
            row['split'] = 'test' if bucket == 0 else 'calibration' if bucket == 1 else 'train'
            rows.append(row)
            counts[group] = counts.get(group, 0) + 1
    (ROOT / 'titles.jsonl.gz').write_bytes(gzip.compress(('\n'.join(json.dumps({k: v for k, v in r.items() if k != 'rowHash'}, ensure_ascii=False, separators=(',', ':')) for r in rows) + '\n').encode(), mtime=0))
    summary = {l: {'rows': sum(r['locale'] == l for r in rows), 'minPerIcon': min(counts.get((l, k), 0) for k in CATALOG), 'maxPerIconExceptChats': max(counts.get((l, k), 0) for k in CATALOG if k != 'chats')} for l in LANGUAGES}
    save_json(ROOT / 'manifest.json', {'round': 3, 'dateUtc': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), 'models': ['google/gemini-2.5-flash-lite', 'openai/gpt-4.1-mini'], 'rows': len(rows), 'languageRejectedUnique': {l: sum(a == l for a, _ in rejected_language) for l in LANGUAGES}, 'coverageComplete': min(counts.get((l, k), 0) for l in LANGUAGES for k in CATALOG) >= 30, 'additionalActualUsd': ledger.get('actualUsd', 0), 'additionalCommittedUsd': committed(), 'additionalCapUsd': CAP, 'unknownRequests': sum(r['actual'] is None for r in ledger['requests']), 'oldTestRows': len(old_hashes), 'oldTestHashDigest': hashlib.sha256('\n'.join(sorted(old_hashes)).encode()).hexdigest(), 'splitRule': 'Preserve every old split; new SHA256(locale+NUL+normalized title), first 32 bits modulo 20: 0=test, 1=calibration, otherwise=train', 'locales': summary})
    return counts

def main():
    import sys
    if '--combine-only' not in sys.argv:
        runtime_key()
    counts = combine()
    if '--combine-only' not in sys.argv:
        for round_id in range(3):
            jobs = []
            for locale in LANGUAGES:
                missing = [k for k in CATALOG if counts.get((locale, k), 0) < (240 if k == 'chats' else 36 if round_id == 0 else 30)]
                batch_size = 12 if locale in WEAK else 24
                for i in range(0, len(missing), batch_size):
                    jobs.append((locale, missing[i:i+batch_size], round_id))
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                list(pool.map(generate, jobs))
            counts = combine()
    print(f'DATASET_ROUND3 rows={sum(counts.values())} actualUsd={ledger.get("actualUsd", 0):.6f} committedUsd={committed():.6f} minPerIcon={min(counts.values())}', flush=True)

if __name__ == '__main__':
    # A thread lock cannot protect independent restart processes. Hold this
    # OS lock until every worker exits, including while handling SIGINT.
    with (ROOT / 'round3_cost.lock').open('a') as owner_lock:
        try:
            fcntl.flock(owner_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit('Generation already owned; no paid request made') from None
        ledger = json.loads(LEDGER.read_text()) if LEDGER.exists() else {'capUsd': CAP, 'requests': []}
        validate_ledger(ledger)
        urllib.request.install_opener(urllib.request.build_opener(NoDatasetRedirect()))
        try:
            main()
        finally:
            combine()
