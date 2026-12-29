# SPDX-License-Identifier: MIT
"""Trusted exact-result delivery acknowledgments, independent of model tool arguments."""
import copy
import hashlib
import json


def content_digest(content):
    return hashlib.sha256(json.dumps(content, ensure_ascii=False, separators=(',', ':')).encode()).hexdigest()


def _transform_contract(output):
    if isinstance(output, str):
        contract = 'original_guardrail_super_v2'
        encoded = output.encode()
    elif isinstance(output, dict):
        contract = 'original_guardrail_super_structured_v1'
        try:
            encoded = json.dumps(output, ensure_ascii=False, separators=(',', ':'), allow_nan=False).encode()
        except (TypeError, ValueError) as error:
            raise ValueError('Invalid structured original tool result') from error
    else:
        raise ValueError('Unsupported original tool result type')
    if len(encoded) > 1_000_000:
        raise ValueError('Observed guardrail output exceeds existing wire bounds')
    return contract


def native_serialized_content(tool_name, output, tool_call_id):
    """Exact pinned list route; final outgoing-message equality remains mandatory.

    Per-result persistence requires a separate actual native observer binding.
    Aggregate persistence uses its separately observed final TOOL body.
    Downgraded multimodal transformations remain unqualified.
    """
    from agent.tool_dispatch_helpers import make_tool_result_message, _is_multimodal_tool_result
    content = output['content'] if _is_multimodal_tool_result(output) else output
    return make_tool_result_message(tool_name, content, tool_call_id)['content']


class DeliveryAcks:
    def __init__(self, epoch):
        if not isinstance(epoch, str) or not epoch:
            raise ValueError('Delivery requires trusted fault epoch')
        self.epoch = epoch
        self.records = {}
        self.consumed = set()
        self.transforms = {}

    def record(self, *, public_call, tool_call_id, serialized_content, raw_result=None):
        if type(public_call) is not int or public_call < 1 or not isinstance(tool_call_id, str) or not tool_call_id or tool_call_id in self.records:
            raise ValueError('Ambiguous trusted tool result identity')
        self.records[tool_call_id] = dict(epoch=self.epoch, public_call=public_call,
            tool_call_id=tool_call_id, result_digest=content_digest(serialized_content), raw_result_digest=content_digest(raw_result))

    def record_trusted(self, receipt):
        if not isinstance(receipt, dict) or set(receipt) != {'epoch', 'public_call', 'tool_call_id', 'result_digest', 'raw_result_digest'} or receipt['epoch'] != self.epoch or type(receipt['public_call']) is not int or receipt['public_call'] < 1 or not isinstance(receipt['tool_call_id'], str) or not receipt['tool_call_id'] or receipt['tool_call_id'] in self.records or not isinstance(receipt['result_digest'], str) or len(receipt['result_digest']) != 64:
            raise ValueError('Invalid trusted delivery receipt')
        self.records[receipt['tool_call_id']] = dict(receipt)

    def observe_guardrail_transform(self, tool_call_id, raw_result, output, serialized_content):
        if tool_call_id not in self.records or tool_call_id in self.consumed or tool_call_id in self.transforms or type(raw_result) is not type(output):
            raise ValueError('Invalid observed original guardrail transform')
        if content_digest(raw_result) != self.records[tool_call_id]['raw_result_digest']:
            raise ValueError('Original guardrail input differs from trusted worker result')
        contract = _transform_contract(output)
        self.transforms[tool_call_id] = dict(observer_contract=contract,
            raw_result_digest=content_digest(raw_result), output_digest=content_digest(output),
            output=copy.deepcopy(output), serialized_result_digest=content_digest(serialized_content))

    def observe_persisted_transform(self, observation):
        from persisted_result_observation import CONTRACT
        identity = observation.get('tool_call_id')
        prior = self.transforms.get(identity)
        if (identity in self.consumed or prior is None or 'native_persistence' in prior
                or observation.get('contract') != CONTRACT
                or observation.get('input_digest') != prior['output_digest']
                or content_digest(observation.get('output')) != observation.get('output_digest')):
            raise ValueError('Unbound or replayed native persistence observation')
        self._verify_aggregate(observation, prior['serialized_result_digest'])
        self.transforms[identity] = dict(prior,
            guardrail_output=copy.deepcopy(prior['output']),
            native_persistence=copy.deepcopy(observation),
            output=observation['output'], output_digest=observation['output_digest'],
            serialized_result_digest=observation['serialized_result_digest'])
        if 'aggregate' in observation:
            self.transforms[identity]['guardrail_serialized_result_digest'] = prior['serialized_result_digest']

    @staticmethod
    def _verify_aggregate(observation, input_serialized_digest):
        if 'aggregate' not in observation:
            return
        from persisted_result_observation import AGGREGATE_CONTRACT
        aggregate = observation['aggregate']
        if (not isinstance(aggregate, dict) or set(aggregate) != {'contract','input_serialized_digest'}
                or aggregate['contract'] != AGGREGATE_CONTRACT
                or aggregate['input_serialized_digest'] != input_serialized_digest
                or observation.get('serialized_result_digest') != content_digest(observation.get('output'))):
            raise ValueError('Native aggregate differs from prior serialized TOOL body')

    def verify(self, acknowledgement, *, serialize=None):
        base_keys = {'epoch', 'public_call', 'tool_call_id', 'result_digest', 'raw_result_digest'}
        if not isinstance(acknowledgement, dict) or set(acknowledgement) not in [base_keys, base_keys | {'guardrail_transform'}]:
            raise ValueError('Invalid result delivery acknowledgement')
        identity = acknowledgement['tool_call_id']
        if not isinstance(identity, str) or identity not in self.records or identity in self.consumed or type(acknowledgement['public_call']) is not int:
            raise ValueError('Unbound, stale, forged or replayed result delivery')
        record = self.records[identity]
        if any(acknowledgement[key] != record[key] for key in base_keys - {'result_digest'}):
            raise ValueError('Delivery ACK differs from trusted dispatch identity')
        transform = acknowledgement.get('guardrail_transform')
        expected = record['result_digest']
        if transform is not None:
            keys = {'observer_contract', 'raw_result_digest', 'output_digest', 'output', 'serialized_result_digest'}
            persisted = isinstance(transform, dict) and 'native_persistence' in transform
            if persisted:
                keys |= {'native_persistence', 'guardrail_output'}
                if 'aggregate' in transform['native_persistence']:
                    keys |= {'guardrail_serialized_result_digest'}
            if not isinstance(transform, dict) or set(transform) != keys or transform['observer_contract'] != _transform_contract(transform['output']) or transform['raw_result_digest'] != record['raw_result_digest'] or content_digest(transform['output']) != transform['output_digest']:
                raise ValueError('Invalid trusted original transform binding')
            if persisted:
                from persisted_result_observation import CONTRACT
                native = transform['native_persistence']
                if (native.get('contract') != CONTRACT or native.get('tool_call_id') != identity
                        or native.get('input_digest') != content_digest(transform['guardrail_output'])
                        or native.get('output') != transform['output']
                        or native.get('output_digest') != transform['output_digest']
                        or native.get('serialized_result_digest') != transform['serialized_result_digest']):
                    raise ValueError('Native persistence chain differs from trusted transform')
                if 'aggregate' in native:
                    prior_serialized = transform['guardrail_serialized_result_digest']
                    if serialize is not None and content_digest(serialize(transform['guardrail_output'], identity)) != prior_serialized:
                        raise ValueError('Aggregate input differs from actual native serialization')
                    # Parent observers have already bound the input; the
                    # contained worker additionally repeats native serialization.
                    self._verify_aggregate(native, prior_serialized)
            expected = transform['serialized_result_digest']
            serialized = (transform['output'] if persisted and 'aggregate' in native else
                serialize(transform['output'], identity)) if serialize is not None else None
            if serialize is not None and content_digest(serialized) != expected:
                raise ValueError('Observed native serialization differs from transform')
        if acknowledgement['result_digest'] != expected:
            raise ValueError('Observed final message differs from native serialization')
        self.consumed.add(identity)
        return acknowledgement['public_call']

    def observed_messages(self, messages):
        """Called only by the seam on actual original outgoing messages."""
        acknowledgements = []
        for message in messages:
            if not isinstance(message, dict) or message.get('role') != 'tool':
                continue
            identity = message.get('tool_call_id')
            if identity not in self.records or identity in self.consumed:
                continue
            record = self.records[identity]
            transform = self.transforms.get(identity)
            expected = transform['serialized_result_digest'] if transform else record['result_digest']
            if content_digest(message.get('content')) != expected:
                raise ValueError('Actual outgoing tool message differs from trusted outcome')
            acknowledgements.append(dict(record, result_digest=expected, **({'guardrail_transform':transform} if transform else {})))
        return acknowledgements
