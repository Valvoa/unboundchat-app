# SPDX-License-Identifier: MIT
import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from network_delivery_ack import DeliveryAcks


class DeliveryAckTest(unittest.TestCase):
    def test_exact_actual_tool_message_only_and_replay_rejected(self):
        tracker = DeliveryAcks('trusted-epoch')
        tracker.record(public_call=1, tool_call_id='actual-id', serialized_content='original-serialized-result')
        self.assertEqual(tracker.observed_messages([dict(role='assistant', tool_call_id='actual-id', content='original-serialized-result')]), [])
        with self.assertRaises(ValueError):
            tracker.observed_messages([dict(role='tool', tool_call_id='actual-id', content='forged')])
        ack = tracker.observed_messages([dict(role='tool', tool_call_id='actual-id', content='original-serialized-result')])[0]
        for key, bad in [('epoch', 'new-epoch'), ('public_call', True), ('tool_call_id', 'invented'), ('result_digest', 'forged')]:
            with self.assertRaises(ValueError):
                tracker.verify(dict(ack, **{key: bad}))
        self.assertEqual(tracker.verify(ack), 1)
        with self.assertRaises(ValueError):
            tracker.verify(ack)
        self.assertEqual(tracker.observed_messages([dict(role='tool', tool_call_id='actual-id', content='original-serialized-result')]), [])

    def test_observed_original_transform_is_exact_and_cannot_be_forged(self):
        tracker = DeliveryAcks('actual-epoch')
        tracker.record(public_call=2, tool_call_id='actual-id', raw_result='trusted worker raw', serialized_content='wrapped raw')
        with self.assertRaises(ValueError):
            tracker.observe_guardrail_transform('actual-id', 'forged input', 'native output', 'wrapped native output')
        tracker.observe_guardrail_transform('actual-id', 'trusted worker raw', 'native output', 'wrapped native output')
        with self.assertRaises(ValueError):
            tracker.observed_messages([dict(role='tool', tool_call_id='actual-id', content='arbitrary prefix wrapped native output')])
        ack = tracker.observed_messages([dict(role='tool', tool_call_id='actual-id', content='wrapped native output')])[0]
        for field, bad in [('raw_result_digest', 'f' * 64), ('output', 'forged output'), ('output_digest', 'f' * 64), ('observer_contract', 'model_claim')]:
            changed = dict(ack, guardrail_transform=dict(ack['guardrail_transform'], **{field:bad}))
            with self.assertRaises(ValueError): tracker.verify(changed, serialize=lambda output, identity: 'wrapped ' + output)
        with self.assertRaises(ValueError):
            tracker.verify(ack, serialize=lambda output, identity: 'different native serialization')
        self.assertEqual(tracker.verify(ack, serialize=lambda output, identity: 'wrapped ' + output), 2)
        with self.assertRaises(ValueError): tracker.verify(ack)

    def test_actual_structured_native_result_serialization_and_delivery(self):
        import copy
        result={'_multimodal':True,'content':[{'type':'text','text':'Controlled native result'}],'meta':{'native_vision':True}}
        tracker=DeliveryAcks('actual-epoch')
        tracker.record(public_call=1,tool_call_id='actual-image',raw_result=result,serialized_content=result['content'])
        tracker.observe_guardrail_transform('actual-image',result,copy.deepcopy(result),result['content'])
        ack=tracker.observed_messages([dict(role='tool',tool_call_id='actual-image',content=result['content'])])[0]
        for field,bad in [('output',dict(result,content=[{'type':'text','text':'Changed'}])),('observer_contract','original_guardrail_super_v2'),('output_digest','f'*64),('raw_result_digest','f'*64)]:
            with self.assertRaises(ValueError):
                tracker.verify(dict(ack,guardrail_transform=dict(ack['guardrail_transform'],**{field:bad})),serialize=lambda output,identity:output['content'])
        with self.assertRaises(ValueError):
            tracker.verify(ack,serialize=lambda output,identity:[])
        self.assertEqual(tracker.verify(ack,serialize=lambda output,identity:output['content']),1)
        with self.assertRaises(ValueError): tracker.verify(ack)

    def test_structured_transform_snapshot_and_invalid_values(self):
        result={'content':[{'type':'text','text':'Actual'}]}
        tracker=DeliveryAcks('actual-epoch')
        tracker.record(public_call=1,tool_call_id='actual-id',raw_result=result,serialized_content=result['content'])
        for invalid in [True, 42, ['arbitrary'], {'invalid':float('nan')}, {'oversized':'x'*1_000_001}]:
            with self.assertRaises(ValueError):
                tracker.observe_guardrail_transform('actual-id',result,invalid,[])
        output={'content':[{'type':'text','text':'Actual'}]}
        tracker.observe_guardrail_transform('actual-id',result,output,output['content'])
        output['content'][0]['text']='Mutation after observation'
        ack=tracker.observed_messages([dict(role='tool',tool_call_id='actual-id',content=result['content'])])[0]
        self.assertEqual(tracker.verify(ack,serialize=lambda output,identity:output['content']),1)


class AggregatePersistenceAckTest(unittest.TestCase):
    def prepared(self):
        from network_delivery_ack import content_digest
        from persisted_result_observation import CONTRACT, AGGREGATE_CONTRACT
        tracker = DeliveryAcks('native-epoch')
        tracker.record(public_call=2, tool_call_id='native-id', raw_result='actual raw', serialized_content='wrapped actual raw')
        tracker.observe_guardrail_transform('native-id', 'actual raw', 'actual guarded', 'wrapped actual guarded')
        observation = dict(contract=CONTRACT, tool_call_id='native-id', tool_name='web_extract',
            input_digest=content_digest('actual guarded'), output='<persisted-output>real native stub</persisted-output>',
            aggregate=dict(contract=AGGREGATE_CONTRACT, input_serialized_digest=content_digest('wrapped actual guarded')))
        observation['output_digest'] = content_digest(observation['output'])
        observation['serialized_result_digest'] = observation['output_digest']
        return tracker, observation

    def test_aggregate_final_body_is_not_wrapped_twice_and_worker_repeats_input_serialization(self):
        tracker, observation = self.prepared()
        tracker.observe_persisted_transform(observation)
        ack = tracker.observed_messages([dict(role='tool', tool_call_id='native-id', content=observation['output'])])[0]
        with self.assertRaises(ValueError):
            tracker.verify(ack, serialize=lambda output, identity: 'wrong ' + output)
        self.assertEqual(tracker.verify(ack, serialize=lambda output, identity: 'wrapped ' + output), 2)
        with self.assertRaises(ValueError): tracker.verify(ack)

    def test_aggregate_wrong_prior_body_or_contract_refused(self):
        import copy
        for field, bad in [('input_serialized_digest', 'f' * 64), ('contract', 'model-claimed')]:
            tracker, observation = self.prepared()
            changed = copy.deepcopy(observation)
            changed['aggregate'][field] = bad
            with self.assertRaises(ValueError): tracker.observe_persisted_transform(changed)

    def test_aggregate_final_hash_wrong_identity_replay_and_missing_native_event_refused(self):
        tracker, observation = self.prepared()
        with self.assertRaises(ValueError): tracker.observed_messages([dict(role='tool', tool_call_id='native-id', content=observation['output'])])
        for field, bad in [('serialized_result_digest', 'f' * 64), ('tool_call_id', 'foreign-id'), ('input_digest', 'f' * 64)]:
            with self.assertRaises(ValueError): tracker.observe_persisted_transform(dict(observation, **{field: bad}))
        tracker.observe_persisted_transform(observation)
        with self.assertRaises(ValueError): tracker.observe_persisted_transform(observation)

    def test_parent_ack_and_tampered_aggregate_input_refused(self):
        import copy
        tracker, observation = self.prepared()
        tracker.observe_persisted_transform(observation)
        ack = tracker.observed_messages([dict(role='tool', tool_call_id='native-id', content=observation['output'])])[0]
        changed = copy.deepcopy(ack)
        changed['guardrail_transform']['guardrail_serialized_result_digest'] = 'f' * 64
        with self.assertRaises(ValueError): tracker.verify(changed)
        self.assertEqual(tracker.verify(ack), 2)
