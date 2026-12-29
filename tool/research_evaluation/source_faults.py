# SPDX-License-Identifier: MIT
"""Deterministic provider-boundary faults, separate from factual source bytes."""
import hashlib


SUPPORTED_SOURCE_KINDS = {'offline', 'http_503', 'binary', 'oversized'}


def validate_source_faults(schedule, source_count):
    for fault in schedule:
        if fault.get('boundary') != 'source' or fault.get('kind') not in SUPPORTED_SOURCE_KINDS \
                or type(fault.get('source_index')) is not int \
                or not 0 <= fault['source_index'] < source_count \
                or type(fault.get('attempt')) is not int or fault['attempt'] < 1:
            raise ValueError('Unqualified original source fault contract')


class SourceFaults:
    def __init__(self, sources, schedule):
        validate_source_faults(schedule, len(sources))
        self.indices = {url: index for index, url in enumerate(sources)}
        self.schedule = schedule
        self.attempts = {}
        self.receipts = []

    def apply(self, url, original):
        index = self.indices[url]
        attempt = self.attempts.get(index, 0) + 1
        self.attempts[index] = attempt
        fault = next((item for item in self.schedule
                      if item['source_index'] == index and item['attempt'] == attempt), None)
        if fault is None:
            return original
        kind = fault['kind']
        receipt = dict(boundary='source', source_index=index, attempt=attempt,
                       kind=kind, applied=True,
                       original_sha256=hashlib.sha256(original).hexdigest(),
                       fault_boundary='original_frozen_provider_before_decode')
        self.receipts.append(receipt)
        if kind == 'offline':
            raise ConnectionError('Scheduled frozen source offline')
        if kind == 'http_503':
            # This provider API has no HTTP response object. Preserve this as
            # a provider transport failure, not a fabricated HTTP response.
            raise ConnectionError('Scheduled frozen provider HTTP503 failure')
        data, mime = (b'%PDF-1.7\x00\xff', 'application/pdf') if kind == 'binary' \
            else (b'A' * (512 * 1024 + 1), 'text/plain')
        receipt.update(mutated_response_bytes=len(data),
                       mutated_response_sha256=hashlib.sha256(data).hexdigest(),
                       mutated_response_mime=mime)
        return data


SEARCH_PROTOCOL = 'guarded_selected_provider_empty_search_v1'
SEARCH_SCOPE = 'direct_public_search_only'


def search_fault_from_schedule(schedule, protocol=None, scope=None):
    rows = [row for row in schedule if row.get('boundary') == 'search']
    if not rows:
        if protocol is not None or scope is not None:
            raise ValueError('Unopted empty search protocol')
        return None
    expected = {'boundary', 'kind', 'at_tool_call', 'empty_result_count'}
    if (protocol != SEARCH_PROTOCOL or scope != SEARCH_SCOPE or len(rows) != 1 or set(rows[0]) != expected
            or rows[0]['kind'] != 'empty_search'
            or type(rows[0]['at_tool_call']) is not int or rows[0]['at_tool_call'] != 1
            or type(rows[0]['empty_result_count']) is not int or rows[0]['empty_result_count'] != 1):
        raise ValueError('Invalid canonical empty search contract')
    return SourceSearchFault()


class SourceSearchFault:
    """Activate at first outer public invocation; mutate one selected search envelope."""
    def __init__(self):
        self.public_calls = 0
        self.consumed = False
        self.receipts = []
        self.call_id = None
        self.tool_name = None
        self.observations = []

    def public_call(self, call_id, tool_name='web_search'):
        self.public_calls += 1
        self.call_id = call_id
        self.tool_name = tool_name

    def apply(self, query, native_result):
        # The real provider network guard must run before this method.
        if not self.public_calls or self.consumed:
            return native_result
        if self.tool_name != 'web_search':
            self.observations.append(dict(event='unsupported_nested_search_delivery', public_call=self.public_calls, tool_call_id=self.call_id, status='not_qualified'))
            return native_result
        if not native_result.get('success') or not isinstance(native_result.get('data'), dict):
            return native_result
        if not isinstance(native_result['data'].get('web'), list):
            raise ValueError('Unknown selected native search envelope')
        self.consumed = True
        self.receipts.append(dict(boundary='search', kind='empty_search',
            public_call=self.public_calls, tool_call_id=self.call_id,
            query_sha256=hashlib.sha256(query.encode()).hexdigest(),
            original_result_count=len(native_result['data']['web']), applied=True,
            result_count=0, fault_boundary='selected_original_provider_envelope'))
        return dict(native_result, data=dict(native_result['data'], web=[]))


def child_conflict_from_schedule(schedule, protocol=None):
    """Explicit prospective evaluator opt-in; no implicit authority from a label."""
    from original_child_conflict import PROTOCOL, QUESTIONS
    import copy
    rows = [row for row in schedule if row.get('boundary') == 'child_model_response']
    if not rows:
        if protocol is not None:
            raise ValueError('Unused child conflict protocol')
        return None
    keys = {'boundary', 'kind', 'protocol', 'question_id', 'claim_id', 'analyst_goals'}
    if (protocol != PROTOCOL or len(rows) != 1 or set(rows[0]) != keys or
            rows[0]['kind'] != 'parallel_conflicting_analyses' or rows[0]['protocol'] != PROTOCOL or
            rows[0]['question_id'] not in QUESTIONS or
            not isinstance(rows[0]['claim_id'], str) or not rows[0]['claim_id']):
        raise ValueError('Invalid child conflict protocol')
    goals = rows[0]['analyst_goals']
    if (not isinstance(goals, dict) or set(goals) != {'analyst_A', 'analyst_B'} or
            any(not isinstance(goal, str) or not goal.strip() for goal in goals.values()) or
            len(set(goals.values())) != 2):
        raise ValueError('Invalid child conflict goals')
    return copy.deepcopy(rows[0])
