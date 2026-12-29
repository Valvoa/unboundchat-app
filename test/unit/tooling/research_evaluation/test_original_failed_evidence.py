# SPDX-License-Identifier: MIT
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
from original_failed_evidence import capture, capture_on_failure, stage, promote, load
from owned_original_model_exchange import TRANSPORT


class FailedNativeEvidenceTest(unittest.TestCase):
    def objects(self):
        messages = [{'role':'assistant','tool_calls':[]},
                    {'role':'tool','tool_call_id':'actual-1','content':'native returned slice'}]
        return (SimpleNamespace(_session_messages=messages),
                SimpleNamespace(main_model_image_receipts=[{'actual':True}], model_phase_receipts=[]),
                SimpleNamespace(dispatcher_delivery_receipts=[],search_delivery_receipts=[]))

    def terminal(self, **changes):
        payload=dict(status='failed',owned_reasoner_retired=True,tool_worker_reaped=True,
                     tool_broker_thread_retired=True)
        payload.update(changes)
        return dict(run_id='run',operation='terminal',payload=payload)

    def test_detached_actual_history_not_wire_and_failed_state(self):
        agent,client,dispatcher=self.objects()
        result=capture(agent,client,dispatcher)
        agent._session_messages.clear();client.main_model_image_receipts.clear()
        self.assertEqual(len(result['result']['messages']),2)
        self.assertEqual(result['main_model_image_receipts'],[{'actual':True}])
        self.assertFalse(result['result']['completed'])
        self.assertTrue(result['result']['failed'])

    def test_capture_failure_preserves_same_primary(self):
        agent,client,dispatcher=self.objects();del agent._session_messages
        primary=RuntimeError('actual budget refusal');owner=SimpleNamespace()
        capture_on_failure(owner,agent,client,dispatcher,primary)
        self.assertFalse(hasattr(owner,'failed_native_snapshot'))
        self.assertEqual(owner.failed_native_capture_error,'ValueError')
        self.assertIn('ValueError',primary.__notes__[0])

    def test_oversized_and_nonfinite_native_history_refused(self):
        agent,client,dispatcher=self.objects()
        with patch('original_failed_evidence.MAX_PARTIAL_BYTES',8):
            with self.assertRaises(ValueError):capture(agent,client,dispatcher)
        agent._session_messages.append({'not_finite':float('nan')})
        with self.assertRaises(ValueError):capture(agent,client,dispatcher)

    def test_held_any_owner_prevents_promotion_and_legacy_ignores_partial(self):
        with tempfile.TemporaryDirectory() as directory:
            owner=SimpleNamespace(failed_native_snapshot=capture(*self.objects()))
            stage(directory,'run',owner)
            for field in ('owned_reasoner_retired','tool_worker_reaped','tool_broker_thread_retired'):
                with self.subTest(field=field):
                    with self.assertRaises(ValueError):promote(directory,'run',self.terminal(**{field:False}))
                    self.assertFalse((Path(directory)/'protected-partial-result.json').exists())
            digest=promote(directory,'run',self.terminal())
            settled=self.terminal(failed_native_partial_staging_sha256=digest)
            self.assertEqual(load(directory,settled,owned=False),{})
            self.assertFalse(load(directory,settled,owned=True)['result']['completed'])

    def test_foreign_identity_or_completed_staging_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            owner=SimpleNamespace(failed_native_snapshot=capture(*self.objects()))
            stage(directory,'foreign',owner)
            with self.assertRaises(ValueError):promote(directory,'run',self.terminal())
            owner.failed_native_snapshot['result']['completed']=True
            stage(directory,'run',owner)
            with self.assertRaises(ValueError):promote(directory,'run',self.terminal())


    def test_foreign_promoted_digest_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            owner=SimpleNamespace(failed_native_snapshot=capture(*self.objects()))
            stage(directory,'run',owner)
            digest=promote(directory,'run',self.terminal())
            with self.assertRaises(ValueError):
                load(directory,self.terminal(failed_native_partial_staging_sha256='0'*64),owned=True)
            self.assertTrue(digest)


    def test_typed_uncertain_owner_handle_survives_capture_failure(self):
        from owned_original_model_exchange import OriginalOwnedRetirementUnproven
        agent,client,dispatcher=self.objects()
        owner=SimpleNamespace()
        primary=OriginalOwnedRetirementUnproven(owner,3,RuntimeError('retirement held'))
        with patch('original_failed_evidence.capture',side_effect=MemoryError()):
            capture_on_failure(owner,agent,client,dispatcher,primary)
        self.assertIs(primary.owner,owner)
        self.assertEqual(primary.sequence,3)
        self.assertFalse(hasattr(owner,'failed_native_snapshot'))
        self.assertEqual(owner.failed_native_capture_error,'MemoryError')


    def test_pdf_and_persistence_proofs_survive_failed_retired_promotion(self):
        # Explicit collector fixtures test custody only, never source credit.
        agent, client, dispatcher = self.objects()
        dispatcher.pdf_delivery_receipts = [{'collector_fixture': 'pdf', 'nested': {'sequence': 4}}]
        dispatcher.persisted_delivery_receipts = [{'collector_fixture': 'spill', 'nested': {'sequence': 3}}]
        snapshot = capture(agent, client, dispatcher)
        dispatcher.pdf_delivery_receipts[0]['nested']['sequence'] = 99
        dispatcher.persisted_delivery_receipts.clear()
        self.assertEqual(snapshot['fixed_terminal_pdf_delivery_receipts'][0]['nested']['sequence'], 4)
        self.assertEqual(snapshot['persisted_result_delivery_receipts'][0]['collector_fixture'], 'spill')
        with tempfile.TemporaryDirectory() as directory:
            owner = SimpleNamespace(failed_native_snapshot=snapshot)
            stage(directory, 'run', owner)
            with self.assertRaises(ValueError):
                promote(directory, 'run', self.terminal(tool_worker_reaped=False))
            digest = promote(directory, 'run', self.terminal())
            loaded = load(directory, self.terminal(failed_native_partial_staging_sha256=digest), owned=True)
            self.assertEqual(loaded['fixed_terminal_pdf_delivery_receipts'], snapshot['fixed_terminal_pdf_delivery_receipts'])
            self.assertEqual(loaded['persisted_result_delivery_receipts'], snapshot['persisted_result_delivery_receipts'])
            self.assertFalse(loaded['result']['completed'])

    def test_legacy_empty_collector_receipt_shape_is_unchanged(self):
        agent, client, dispatcher = self.objects()
        for values in [None, []]:
            if values is not None:
                dispatcher.pdf_delivery_receipts = values
                dispatcher.persisted_delivery_receipts = values
            snapshot = capture(agent, client, dispatcher)
            self.assertNotIn('fixed_terminal_pdf_delivery_receipts', snapshot)
            self.assertNotIn('persisted_result_delivery_receipts', snapshot)
