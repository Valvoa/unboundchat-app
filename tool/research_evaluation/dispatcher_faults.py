# SPDX-License-Identifier: MIT
"""Declared argument injection; actual native dispatch remains the validation authority."""
import copy
import hashlib
import json

PROTOCOL = 'native_public_dispatcher_arguments_v1'
KINDS = {'invalid_optional_argument', 'excessive_batch'}


def digest(value):
    return hashlib.sha256(json.dumps(value, ensure_ascii=False, separators=(',', ':'), allow_nan=False).encode()).hexdigest()


def from_schedule(schedule, protocol=None, *, admitted_urls=None, known_urls=None):
    rows = [row for row in schedule if row.get('boundary') == 'dispatcher']
    if not rows:
        if protocol is not None or admitted_urls is not None:
            raise ValueError('Dispatcher fault protocol without a fault')
        return None
    if protocol != PROTOCOL or len(rows) != 1:
        raise ValueError('Unqualified dispatcher fault protocol')
    row = rows[0]
    if set(row) != {'boundary', 'kind', 'public_dispatcher_validation'} or not isinstance(row['kind'], str) or row['kind'] not in KINDS or row['public_dispatcher_validation'] is not True:
        raise ValueError('Invalid canonical dispatcher fault declaration')
    if admitted_urls is not None and not isinstance(admitted_urls, (list, tuple)):
        raise ValueError('Invalid declared dispatcher URLs')
    urls = tuple(admitted_urls or ())
    if row['kind'] != 'excessive_batch' and admitted_urls is not None:
        raise ValueError('Unexpected dispatcher batch declaration')
    if known_urls is not None and any(url not in known_urls for url in urls):
        raise ValueError('Dispatcher batch has undeclared authority')
    if row['kind'] == 'excessive_batch' and (len(urls) != 6 or any(not isinstance(url, str) for url in urls) or len(set(urls)) != 6):
        raise ValueError('Excessive batch needs exactly six distinct frozen authorities')
    return DispatcherFault(row['kind'], urls)


class DispatcherFault:
    def __init__(self, kind, urls):
        self.kind, self.urls = kind, urls
        self.public_calls = 0
        self.applied = False
        self.receipts = []
        self._pending = None

    def before(self, name, arguments, tool_call_id):
        self.public_calls += 1
        if self.applied or name != ('read_file' if self.kind == 'invalid_optional_argument' else 'web_extract'):
            return arguments
        if not isinstance(arguments, dict) or not isinstance(tool_call_id, str) or not tool_call_id:
            raise ValueError('Ambiguous injected public call')
        injected = copy.deepcopy(arguments)
        if self.kind == 'invalid_optional_argument':
            injected['offset'] = 'not_an_integer'
        else:
            injected['urls'] = list(self.urls)
        self.applied = True
        receipt = dict(boundary='dispatcher', kind=self.kind, applied=digest(arguments) != digest(injected),
                       argument_origin='injected' if digest(arguments) != digest(injected) else 'model_already_faulty',
                       public_call=self.public_calls, tool_call_id=tool_call_id,
                       raw_model_arguments_sha256=digest(arguments),
                       dispatched_arguments_sha256=digest(injected),
                       injection_origin='declared_evaluation_boundary', activation='first_matching_outer_public_dispatch',
                       original_tool_body_unchanged=True)
        self.receipts.append(receipt)
        self._pending = receipt
        return injected

    def returned(self, tool_call_id, result):
        if self._pending is not None and self._pending['tool_call_id'] == tool_call_id:
            self._pending['actual_result_sha256'] = digest(result)
            self._pending['actual_dispatch_returned'] = True
            self._pending = None
