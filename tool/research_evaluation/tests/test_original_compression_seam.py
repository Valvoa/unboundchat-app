# SPDX-License-Identifier: MIT
"""Strict declaration, earliest auxiliary gate, and uncaught budget stop."""
import sys
from pathlib import Path
import unittest
from unittest.mock import patch
from types import ModuleType, SimpleNamespace
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from original_compression_seam import declared_profile, install_native_compression, MODEL_PHASE

class Stop(BaseException):
    pass

class CompressionTests(unittest.TestCase):
    def test_declaration(self):
        self.assertIsNone(declared_profile(None))
        self.assertIsNone(declared_profile({'supports_vision':False}))
        self.assertEqual(declared_profile({'supports_vision':True,'context_length':258400,'max_output_tokens':4096})['context_length'],258400)
        for value in ({'supports_vision':False,'context_length':258400}, {'supports_vision':False,'context_length':258401,'max_output_tokens':4096}, {'supports_vision':False,'context_length':True,'max_output_tokens':1}, {'supports_vision':False,'context_length':258400,'max_output_tokens':4097}, {'supports_vision':False,'extra':True}):
            with self.assertRaises(ValueError):declared_profile(value)

    def test_real_call_frame_guard_and_stop(self):
        agent=ModuleType('agent');aux=ModuleType('agent.auxiliary_client');comp=ModuleType('agent.context_compressor');conversation=ModuleType('agent.conversation_compression')
        conversation.check_compression_model_feasibility=lambda agent:None
        agent.conversation_compression=conversation
        def resolve(provider, model=None, async_mode=False, raw_codex=False, explicit_base_url=None, explicit_api_key=None, api_mode=None, main_runtime=None, is_vision=False, task=None):
            raise AssertionError('Auth lookup must never happen')
        aux.resolve_provider_client=resolve
        client=SimpleNamespace(agent=None);observed=[]
        def native(**kwargs):
            observed.append(MODEL_PHASE.get())
            actual,model=aux.resolve_provider_client('custom','gpt-6.1-sol',explicit_base_url='https://evaluation.invalid/v1',explicit_api_key='evaluation-no-credential',api_mode='chat_completions',task='compression')
            self.assertIs(actual,client)
            raise Stop('budget')
        aux.call_llm=native;agent.auxiliary_client=aux;agent.context_compressor=comp
        def abort(reason):raise Stop(reason)
        with patch.dict(sys.modules,{'agent':agent,'agent.auxiliary_client':aux,'agent.context_compressor':comp,'agent.conversation_compression':conversation}):
            install_native_compression(client,abort)
            with self.assertRaises(Stop):aux.resolve_provider_client('auto',task='compression')
            with self.assertRaises(Stop):aux.call_llm(task='title',messages=[])
            with self.assertRaises(Stop):comp.call_llm(task='title',main_runtime={})
            runtime=dict(model='gpt-6.1-sol',provider='custom',base_url='https://evaluation.invalid/v1',api_key='evaluation-no-credential',api_mode='chat_completions')
            with self.assertRaisesRegex(Stop,'budget'):comp.call_llm(task='compression',main_runtime=runtime)
            self.assertEqual(observed,['compression'])
            self.assertEqual(MODEL_PHASE.get(),'main')
            with self.assertRaises(Stop):aux._create_openai_client(api_key='unapproved',base_url='https://evaluation.invalid/v1')

    def test_actual_probe_agent_identity_and_separate_purpose(self):
        from original_compression_seam import METADATA_PROBE
        agent_module=ModuleType('agent');aux=ModuleType('agent.auxiliary_client');comp=ModuleType('agent.context_compressor');conversation=ModuleType('agent.conversation_compression')
        def resolver(provider,model=None,async_mode=False,raw_codex=False,explicit_base_url=None,explicit_api_key=None,api_mode=None,main_runtime=None,is_vision=False,task=None):raise AssertionError('Original auth route must not execute')
        aux.resolve_provider_client=resolver;aux.call_llm=lambda **kwargs:None
        runtime=dict(model='gpt-6.1-sol',provider='custom',base_url='https://evaluation.invalid/v1',api_key='evaluation-no-credential',api_mode='chat_completions');actual_agent=SimpleNamespace(_current_main_runtime=lambda:runtime);client=SimpleNamespace(agent=actual_agent)
        def actual_probe(agent):
            self.assertTrue(METADATA_PROBE.get());self.assertEqual(MODEL_PHASE.get(),'main')
            result,model=aux.resolve_provider_client('custom',model='gpt-6.1-sol',explicit_base_url='https://evaluation.invalid/v1',explicit_api_key='evaluation-no-credential',api_mode='chat_completions')
            self.assertIs(result,client)
            with self.assertRaises(Stop):aux.resolve_provider_client('custom',model='wrong-model',explicit_base_url='https://evaluation.invalid/v1',explicit_api_key='evaluation-no-credential',api_mode='chat_completions')
            return 'checked'
        conversation.check_compression_model_feasibility=actual_probe;agent_module.auxiliary_client=aux;agent_module.context_compressor=comp;agent_module.conversation_compression=conversation
        def abort(reason):raise Stop(reason)
        with patch.dict(sys.modules,{'agent':agent_module,'agent.auxiliary_client':aux,'agent.context_compressor':comp,'agent.conversation_compression':conversation}):
            install_native_compression(client,abort)
            forged_agent=SimpleNamespace(_current_main_runtime=lambda:runtime)
            with self.assertRaisesRegex(Stop,'Untrusted'):conversation.check_compression_model_feasibility(forged_agent)
            self.assertFalse(METADATA_PROBE.get())
            self.assertEqual(conversation.check_compression_model_feasibility(actual_agent),'checked')
            self.assertFalse(METADATA_PROBE.get())
            with self.assertRaises(Stop):aux.resolve_provider_client('custom',model='gpt-6.1-sol',explicit_base_url='https://evaluation.invalid/v1',explicit_api_key='evaluation-no-credential',api_mode='chat_completions')

    def test_model_request_forbidden_in_metadata_probe(self):
        from original_compression_seam import METADATA_PROBE
        from original_hermes_bridge import SeamClient,EvaluationSeamAbort
        exchange=SimpleNamespace(sequence=0);client=SeamClient(exchange,object());token=METADATA_PROBE.set(True)
        try:
            with self.assertRaisesRegex(EvaluationSeamAbort,'forbidden'):client.create(model='gpt-6.1-sol',messages=[],tools=[])
        finally:METADATA_PROBE.reset(token)
        self.assertEqual(exchange.sequence,0);self.assertEqual(client.model_phase_receipts,[])
