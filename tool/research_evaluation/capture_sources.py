# SPDX-License-Identifier: MIT
"""Preserve declared public primary-source bytes; never auto-qualify an oracle."""
import argparse
import datetime
import hashlib
import json
import math
import multiprocessing
import time
from pathlib import Path
import re
from urllib.parse import urlsplit
from urllib.request import Request, ProxyHandler, HTTPRedirectHandler, build_opener
from protocol import atomic_json


def _capture_response(url, allowed_hosts, deadline, max_bytes):
    parsed = urlsplit(url)
    if parsed.scheme != 'https' or parsed.hostname not in allowed_hosts or parsed.username or parsed.password:
        raise ValueError('Source must be a declared public HTTPS authority')
    if re.search(r'(?:api[_-]?key|token|password|secret)=', parsed.query, re.I):
        raise ValueError('Credential-bearing source URL refused')
    name = hashlib.sha256(url.encode()).hexdigest()
    # No machine proxy credential/config inheritance for public-source freezing.
    class DeclaredRedirect(HTTPRedirectHandler):
        def redirect_request(self, request, response, code, message, headers, new_url):
            if time.monotonic() >= deadline:
                raise TimeoutError('public_source_deadline_exhausted')
            target = urlsplit(new_url)
            if target.scheme != 'https' or target.hostname not in allowed_hosts \
                    or target.username or target.password:
                raise ValueError('Redirect left declared public authorities')
            return super().redirect_request(request, response, code, message, headers, new_url)
    opener = build_opener(ProxyHandler({}), DeclaredRedirect())
    request = Request(url, headers={'User-Agent': 'UnboundChat-public-source-evaluation/1.0'})
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError('public_source_deadline_exhausted')
    with opener.open(request, timeout=remaining) as response:
        if urlsplit(response.url).hostname not in allowed_hosts:
            raise ValueError('Redirect left declared public authorities')
        data = response.read(max_bytes + 1)
        if len(data) > max_bytes:
            raise ValueError('Public source exceeds declared byte budget')
        receipt = dict(version=1, source_url=url, final_url=response.url,
            captured_utc=datetime.datetime.now(datetime.timezone.utc).isoformat(),
            status_code=response.status, content_type=response.headers.get('content-type'),
            bytes=len(data), sha256=hashlib.sha256(data).hexdigest(), path=name + '.source',
            source_status='captured_not_factually_reviewed', oracle_status='unqualified')
    return receipt, data


def _capture_worker(channel, url, allowed_hosts, deadline, max_bytes):
    # This process owns every potentially blocking DNS, redirect and body read.
    # Only the parent publishes evidence after the complete response arrives.
    try:
        try:
            receipt, data = _capture_response(url, allowed_hosts, deadline, max_bytes)
            channel.send(('ok', receipt, data))
        except (ValueError, TimeoutError) as error:
            channel.send(('error', type(error).__name__, str(error)))
        except Exception as error:
            channel.send(('error', 'OSError', 'public_source_io_failed'))
    finally:
        channel.close()


def capture(url, directory, allowed_hosts, *, timeout=20, max_bytes=2_000_000):
    if not math.isfinite(timeout) or timeout <= 0:
        raise ValueError('positive_finite_capture_timeout_required')
    deadline = time.monotonic() + timeout
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    context = multiprocessing.get_context('spawn')
    parent, child = context.Pipe(duplex=False)
    process = context.Process(target=_capture_worker,
        args=(child, url, allowed_hosts, deadline, max_bytes))
    started = False
    try:
        process.start()
        started = True
        child.close()
        if not parent.poll(max(0, deadline - time.monotonic())):
            raise TimeoutError('public_source_deadline_exhausted')
        try:
            result = parent.recv()
        except EOFError as error:
            raise OSError('public_source_worker_exited') from error
        if time.monotonic() >= deadline:
            raise TimeoutError('public_source_deadline_exhausted')
        if result[0] == 'error':
            error_type = {'ValueError': ValueError, 'TimeoutError': TimeoutError,
                          'OSError': OSError}[result[1]]
            raise error_type(result[2])
        _, receipt, data = result
    finally:
        child.close()
        parent.close()
        if started:
            if process.is_alive():
                process.terminate()
            process.join(timeout=.2)
            if process.is_alive():
                process.kill()
                process.join(timeout=.2)
            if process.is_alive():
                raise RuntimeError('public_source_worker_retirement_unproven')
        process.close()
    path = directory / receipt['path']
    path.write_bytes(data)
    path.chmod(0o600)
    atomic_json(directory / (receipt['path'].removesuffix('.source') + '.receipt.json'), receipt)
    return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--catalog', required=True)
    parser.add_argument('--output', required=True)
    parser.add_argument('--limit', type=int, default=10)
    args = parser.parse_args()
    catalog = json.loads(Path(args.catalog).read_text())
    receipts, seen = [], set()
    for question in catalog['questions']:
        for source in question['primary_source_candidates']:
            url = source['url']
            if url in seen or len(seen) >= args.limit:
                continue
            seen.add(url)
            try:
                receipt = capture(url, args.output, source['allowed_hosts'])
                receipts.append(receipt)
            except Exception as error:
                receipts.append(dict(source_url=url, status='capture_timed_out' if isinstance(error, TimeoutError) else 'capture_failed', error_type=type(error).__name__,
                                     oracle_status='unqualified'))
    atomic_json(Path(args.output) / 'capture-ledger.json', dict(version=1, receipts=receipts,
        factual_oracle_qualification='independent_review_required_before_task_execution'))
    print(json.dumps(dict(source_count=len(receipts), captured=sum('sha256' in r for r in receipts))))


if __name__ == '__main__':
    main()
