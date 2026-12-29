# SPDX-License-Identifier: MIT
"""V2 global outage starts at the first tool and restores after first failed fetch delivery."""
import hashlib


PROTOCOL = 'global_network_pause_restore_v2'


class NetworkPauseRestore:
    def __init__(self, *, at_tool_call=1):
        if type(at_tool_call) is not int or at_tool_call != 1:
            raise ValueError('Only canonical first public call is qualified')
        self.state = 'armed'
        self.failed_outer_call = None
        self.public_calls = 0
        self.egresses = 0
        self.failed_sources = set()
        self.retries = {}
        self.retry_public_call = None
        self.active = set()
        self.delivered = set()
        self.recovered_sources = set()
        self.receipts = []

    def public_call(self):
        self.public_calls += 1
        self.active.add(self.public_calls)
        if self.public_calls == 1:
            self.state = 'offline'
            self.receipts.append(dict(event='network_paused', public_call=1, protocol=PROTOCOL))
        return self.public_calls

    def egress(self, call, logical_source):
        if type(call) is not int or call not in self.active or not isinstance(logical_source, str) or not logical_source:
            raise ValueError('Egress lacks active public call/source identity')
        self.egresses += 1
        digest = hashlib.sha256(logical_source.encode()).hexdigest()
        if self.failed_outer_call is None and self.state == 'offline':
            self.failed_outer_call = call
        offline = self.state == 'offline'
        if offline:
            self.failed_sources.add(digest)
        elif self.state == 'restored' and digest in self.failed_sources:
            if self.retry_public_call is None:
                self.retry_public_call = call
            elif self.retry_public_call != call:
                raise ValueError('Global public retry invocation exhausted')
            self.retries[digest] = self.retries.get(digest, 0) + 1
            if self.retries[digest] > 1:
                raise ValueError('Failed logical source retry exhausted')
        self.receipts.append(dict(event='egress', public_call=call, egress=self.egresses,
                                  source_digest=digest, offline=offline))
        return offline

    def result_delivered(self, call, *, failed, actual_result_id, failure_visible=True):
        if type(call) is not int or call not in self.active or type(failed) is not bool or not isinstance(actual_result_id, str) or not actual_result_id:
            raise ValueError('Restoration requires actual delivered result identity')
        if type(failure_visible) is not bool:
            raise ValueError('Failure visibility must be explicit boolean')
        if call == self.failed_outer_call and self.state == 'offline' and failure_visible and not failed:
            raise ValueError('Offline first public call must deliver failure')
        self.active.remove(call)
        self.delivered.add(call)
        if call == self.failed_outer_call and self.state == 'offline' and failure_visible:
            self.state = 'restored'
        self.receipts.append(dict(event='result_delivered', public_call=call, failed=failed,
                                  actual_result_id=actual_result_id, state=self.state))


    def recovered(self, call, source):
        digest = hashlib.sha256(source.encode()).hexdigest()
        if self.state == 'restored' and call == self.retry_public_call and digest in self.failed_sources:
            self.recovered_sources.add(digest)
            self.receipts.append(dict(event='source_recovered', public_call=call, source_digest=digest))

    @property
    def qualified(self):
        return self.state == 'restored' and self.retry_public_call in self.delivered and bool(self.failed_sources) and self.failed_sources <= self.recovered_sources


def from_schedule(schedule, protocol=None):
    if not isinstance(schedule, list) or any(not isinstance(row, dict) for row in schedule):
        raise ValueError('Fault schedule requires explicit object rows')
    rows = [row for row in schedule if isinstance(row, dict) and row.get('boundary') == 'network']
    if not rows:
        if protocol is not None:
            raise ValueError('Network protocol requires explicit scheduled fault')
        return None
    if protocol != PROTOCOL:
        raise ValueError('Network pause requires explicit v2 protocol')
    expected = dict(boundary='network', kind='network_pause_restore', at_tool_call=1,
                    restore_after_failed_fetch=True, max_retries_after_restore=1)
    if len(rows) != 1 or rows[0] != expected or set(rows[0]) != set(expected) or \
            type(rows[0]['at_tool_call']) is not int or type(rows[0]['max_retries_after_restore']) is not int or \
            type(rows[0]['restore_after_failed_fetch']) is not bool:
        raise ValueError('Invalid canonical global network pause/restore schedule')
    return NetworkPauseRestore()


# Kept separate from transport behavior: only actual successful source bytes qualify recovery.
