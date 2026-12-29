# SPDX-License-Identifier: MIT
"""Opt-in bounded public-query probe of documented free original MCP helpers.

No framework model, paid credentials, rescue, ring or app integration is used.
Only Exa/Parallel endpoints independently documented as anonymous free qualify.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import hashlib
from urllib.parse import urlsplit

PIN = 'b7200efef01dce2097c3c5556843ff3cd2764789'
QUERIES = [
    ('attention_paper', 'site:arxiv.org Attention Is All You Need 1706.03762', 'arxiv.org'),
    ('sqlite_release', 'site:sqlite.org releaselog 3.48.0', 'sqlite.org'),
    ('curl_advisory', 'site:curl.se CVE-2023-38545 SOCKS5', 'curl.se'),
    ('postgres_restore', 'site:postgresql.org docs pg_restore single transaction', 'postgresql.org'),
    ('chromium_deprecation', 'site:developer.chrome.com deprecating unload event', 'developer.chrome.com'),
    ('nrel_efficiency', 'site:nrel.gov best research cell efficiency chart', 'nrel.gov')]


def relevance(items, question):
    """Predeclared independent discovery checks; these do not score answers."""
    primary = semantic = exact = False
    for item in items[:5]:
        url = item.get('url', '')
        host = urlsplit(url).hostname or ''
        primary |= any(host == expected or host.endswith('.' + expected)
                       for expected in question['primary_hosts'])
        exact |= url.rstrip('/') == question.get('primary_url', '').rstrip('/')
        text = ' '.join(str(item.get(key, '')) for key in ('title', 'description', 'snippet', 'text')).lower()
        path = urlsplit(url).path.lower()
        semantic |= (all(token.lower() in path for token in question.get('semantic_path_all', []))
                     and all(any(token.lower() in text for token in group)
                             for group in question.get('semantic_text_groups', [])))
    return dict(primary_host_in_top5=primary, exact_primary_url_in_top5=exact,
                semantic_in_top5=semantic)


def validate_window_separation(previous, corpus_sha256, now):
    if previous.get('corpus_sha256') != corpus_sha256:
        raise ValueError('Repeat window must use the identical frozen corpus')
    finished = previous['started_unix_seconds'] + previous['elapsed_seconds']
    if now - finished < 600:
        raise ValueError('Repeat window requires 600 seconds after previous completion')


def child(upstream, vendor, query):
    sys.path.insert(0, upstream)
    import requests
    from plugins.web import keyless_mcp
    endpoint = keyless_mcp.EXA_MCP_URL if vendor == 'exa' else keyless_mcp.PARALLEL_MCP_URL
    original = requests.Session.send
    transport_receipts = []

    def guarded(self, request, **kwargs):
        if request.url != endpoint or request.method != 'POST' or any(
                key.lower() in {'authorization', 'x-api-key', 'cookie'} for key in request.headers):
            raise ValueError('Probe refused undeclared endpoint/method/credentials')
        kwargs['allow_redirects'] = False
        response = original(self, request, **kwargs)
        transport_receipts.append(dict(endpoint=request.url, status=response.status_code,
            content_type=response.headers.get('Content-Type'), bytes=len(response.content)))
        return response

    requests.Session.send = guarded
    started = time.monotonic()
    result = getattr(keyless_mcp, vendor + '_search_keyless')(query, 5)
    print(json.dumps(dict(result=result, transport_receipts=transport_receipts,
                         milliseconds=round((time.monotonic() - started) * 1000))))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--upstream', required=True)
    parser.add_argument('--python', required=True)
    parser.add_argument('--output', required=True)
    parser.add_argument('--child', choices=['exa', 'parallel'])
    parser.add_argument('--query')
    parser.add_argument('--corpus')
    parser.add_argument('--previous-window')
    args = parser.parse_args()
    if args.child:
        child(args.upstream, args.child, args.query)
        return
    actual = subprocess.check_output(['git', '-C', args.upstream, 'rev-parse', 'HEAD'], text=True).strip()
    if actual != PIN or subprocess.call(['git', '-C', args.upstream, 'diff', '--quiet', 'HEAD']):
        raise ValueError('Pinned original source provenance mismatch')
    corpus = json.loads(Path(args.corpus).read_text()) if args.corpus else None
    corpus_sha256 = hashlib.sha256(Path(args.corpus).read_bytes()).hexdigest() if args.corpus else None
    if args.previous_window:
        if not args.corpus:
            raise ValueError('Repeat window requires a frozen corpus')
        validate_window_separation(json.loads(Path(args.previous_window).read_text()), corpus_sha256, time.time())
    output = Path(args.output)
    output.mkdir(parents=True, exist_ok=False, mode=0o700)
    rows = []
    questions = corpus['questions'] if corpus else [dict(id=identity, query=query,
        primary_hosts=[host]) for identity, query, host in QUERIES]
    if not 1 <= len(questions) <= 30 or len({row['id'] for row in questions}) != len(questions):
        raise ValueError('Invalid bounded public discovery corpus')
    started = time.monotonic()
    with tempfile.TemporaryDirectory(prefix='original-free-public-probe-') as temporary:
        environment = dict(PATH=os.defpath, HOME=temporary, HERMES_HOME=temporary,
                           PYTHONIOENCODING='utf-8', PYTHONDONTWRITEBYTECODE='1')
        for vendor in ('exa', 'parallel'):
            for question in questions:
                identity, query = question['id'], question['query']
                if time.monotonic() - started >= 600:
                    break
                target = output / f'{vendor}-{identity}.json'
                command = [args.python, str(Path(__file__).resolve()), '--upstream', args.upstream,
                    '--python', args.python, '--output', str(output), '--child', vendor, '--query', query]
                try:
                    process = subprocess.run(command, env=environment, capture_output=True, text=True, timeout=40)
                    raw = json.loads(process.stdout) if process.returncode == 0 else dict(status='child_failed')
                except subprocess.TimeoutExpired:
                    raw = dict(status='bounded_timeout')
                target.write_text(json.dumps(raw, ensure_ascii=False))
                target.chmod(0o600)
                items = raw.get('result', {}).get('data', {}).get('web', [])
                rows.append(dict(vendor=vendor, question=identity, expected_primary_hosts=question['primary_hosts'],
                    **relevance(items, question), result_count=len(items),
                    status=raw.get('status', 'ok' if raw.get('result', {}).get('success') is True else 'failed'),
                    transport_receipts=raw.get('transport_receipts', []),
                    milliseconds=raw.get('milliseconds')))
                (output / 'receipt.json').write_text(json.dumps(dict(version=1, upstream_commit=PIN,
                    scope='public_discovery_only_not_whole_question_answers',
                    corpus_sha256=corpus_sha256,
                    started_unix_seconds=time.time() - (time.monotonic() - started),
                    elapsed_seconds=round(time.monotonic() - started, 3),
                    model_calls=0, paid_credentials_used=False, rescue_or_ring_used=False, rows=rows), indent=2))
                (output / 'receipt.json').chmod(0o600)
                if any(row['status'] == 429 for row in raw.get('transport_receipts', [])):
                    break


if __name__ == '__main__':
    main()
