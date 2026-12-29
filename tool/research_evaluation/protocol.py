# SPDX-License-Identifier: MIT
"""Atomic, bounded model seam shared with the production evaluation bridge."""
import json
import os
from pathlib import Path
import time


def atomic_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    temporary = path.with_name(path.name + '.tmp')
    with temporary.open('w', encoding='utf-8') as stream:
        os.chmod(temporary, 0o600)
        json.dump(value, stream, ensure_ascii=False)
        stream.flush()
        os.fsync(stream.fileno())
    temporary.replace(path)


class ModelExchange:
    def __init__(self, directory, run_id, *, timeout=180, max_calls=30,
                 max_response_bytes=2_000_000):
        self.directory = Path(directory)
        self.run_id = run_id
        self.timeout = timeout
        self.max_calls = max_calls
        self.max_response_bytes = max_response_bytes
        self.sequence = 0
        self.receipts = []

    def request(self, messages, tools, *, request_kind=None, max_tokens=None):
        if request_kind is not None and request_kind not in ('main', 'compression'):
            raise ValueError('Invalid original model request kind')
        if max_tokens is not None and (type(max_tokens) is not int or max_tokens <= 0):
            raise ValueError('Invalid original native max_tokens')
        if self.sequence >= self.max_calls:
            raise RuntimeError('Model call budget exhausted')
        self.sequence += 1
        sequence = self.sequence
        prefix = f'model-{sequence:06d}'
        response_path = self.directory / f'{prefix}.response.json'
        if response_path.exists():
            raise RuntimeError('Stale model response exists before request')
        envelope = dict(version=1, run_id=self.run_id, sequence=sequence,
                        operation='model_request', payload=dict(messages=messages,
                        tools=tools, model_request_seq=sequence, run_id=self.run_id))
        if request_kind is not None:
            envelope['payload']['request_kind'] = request_kind
            envelope['payload']['max_tokens'] = max_tokens
        elif max_tokens is not None:
            envelope['payload']['max_tokens'] = max_tokens
        atomic_json(self.directory / f'{prefix}.request.json', envelope)
        deadline = time.monotonic() + self.timeout
        while not response_path.exists():
            if time.monotonic() >= deadline:
                raise TimeoutError('Model response deadline exceeded')
            time.sleep(min(.05, max(0, deadline - time.monotonic())))
        if response_path.stat().st_size > self.max_response_bytes:
            raise ValueError('Model response exceeds byte budget')
        value = json.loads(response_path.read_text(encoding='utf-8'))
        expected = dict(version=1, run_id=self.run_id, sequence=sequence,
                        operation='model_response')
        if any(value.get(key) != item for key, item in expected.items()):
            raise ValueError('Model response envelope mismatch')
        payload = value.get('payload')
        if isinstance(payload, dict) and payload.get('failure'):
            raise RuntimeError('External reasoner failed: ' + str(payload['failure']))
        if not isinstance(payload, dict) or not isinstance(payload.get('content'), str):
            raise ValueError('Invalid model content')
        calls = payload.get('tool_calls', [])
        if not isinstance(calls, list) or len(calls) > 32:
            raise ValueError('Invalid tool call batch')
        for call in calls:
            if not isinstance(call, dict) or not isinstance(call.get('name'), str):
                raise ValueError('Invalid tool name')
            arguments = call.get('arguments_json')
            if not isinstance(arguments, str) or not isinstance(json.loads(arguments), dict):
                raise ValueError('Tool arguments must encode an object')
        self.receipts.append(dict(sequence=sequence, tool_call_count=len(calls),
                                  usage=payload.get('usage')))
        return payload
