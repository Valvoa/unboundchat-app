# SPDX-License-Identifier: MIT
"""Opt-in native Hermes compression through the same contained model seam."""
from contextvars import ContextVar
import inspect

MODEL_PHASE = ContextVar('evaluation_original_model_phase', default='main')
METADATA_PROBE = ContextVar('evaluation_original_compression_metadata_probe', default=False)
MODEL = 'gpt-6.1-sol'
BASE_URL = 'https://evaluation.invalid/v1'
KEY = 'evaluation-no-credential'


def declared_profile(profile):
    if profile is None:
        return None
    if not isinstance(profile, dict) or not {'supports_vision'} <= set(profile) or set(profile) - {'supports_vision', 'context_length', 'max_output_tokens'}:
        raise ValueError('Invalid original declared model profile')
    if type(profile['supports_vision']) is not bool:
        raise ValueError('Invalid original declared vision capability')
    present = {'context_length', 'max_output_tokens'} & set(profile)
    if not present:
        return None
    if len(present) != 2:
        raise ValueError('Original context/output declaration must be paired')
    context, output = profile['context_length'], profile['max_output_tokens']
    if type(context) is not int or type(output) is not int or not 8192 <= context <= 258400 or not 1 <= output <= 4096 or output >= context:
        raise ValueError('Invalid original declared token limits')
    return dict(context_length=context, max_output_tokens=output)


def install_native_compression(client, abort, *, client_selector=None):
    """Keep native call preparation; reject every route before auth resolution."""
    from agent import auxiliary_client as auxiliary
    from agent import context_compressor as compressor
    from agent import conversation_compression as conversation
    original_call = auxiliary.call_llm
    original_feasibility = conversation.check_compression_model_feasibility
    resolver_signature = inspect.signature(auxiliary.resolve_provider_client)

    def selected():
        if client_selector is None:
            return client  # Legacy seam does not require an owned graph.
        actual = client_selector()
        if actual.exchange is not client.exchange or actual.model_budget is not client.model_budget:
            abort('Original compression forked owner budget')
        return actual

    def constructor(*, api_key, base_url, **kwargs):
        if (MODEL_PHASE.get() != 'compression' and not METADATA_PROBE.get()) or api_key != KEY or base_url != BASE_URL:
            abort('Unapproved original auxiliary client constructor')
        actual = selected()
        if client_selector is not None:
            return actual.exchange.client(actual, actual.agent)
        return actual

    def resolver(*args, **kwargs):
        values = resolver_signature.bind(*args, **kwargs)
        values.apply_defaults()
        route = values.arguments
        purpose_valid = (MODEL_PHASE.get() == 'compression' and route['task'] == 'compression') or (METADATA_PROBE.get() and route['task'] is None)
        if (not purpose_valid
                or route['provider'] != 'custom' or route['model'] != MODEL
                or route['async_mode'] or route['raw_codex'] or route['is_vision']
                or route['explicit_base_url'] != BASE_URL or route['explicit_api_key'] != KEY
                or route['api_mode'] != 'chat_completions'):
            abort('Unapproved original auxiliary provider identity')
        return auxiliary._create_openai_client(api_key=KEY, base_url=BASE_URL), MODEL

    def native_call(*args, **kwargs):
        if args or kwargs.get('task') != 'compression':
            abort('Unexpected original auxiliary task')
        runtime = kwargs.get('main_runtime') or {}
        if any(runtime.get(key) != value for key, value in dict(model=MODEL, provider='custom', base_url=BASE_URL, api_key=KEY, api_mode='chat_completions').items()):
            abort('Original compression main identity mismatch')
        token = MODEL_PHASE.set('compression')
        try:
            return original_call(**kwargs)
        finally:
            MODEL_PHASE.reset(token)

    def actual_feasibility(agent):
        if agent is not selected().agent or agent is None:
            abort('Untrusted original compression feasibility agent')
        runtime = agent._current_main_runtime()
        if any(runtime.get(key) != value for key, value in dict(model=MODEL, provider='custom', base_url=BASE_URL, api_key=KEY, api_mode='chat_completions').items()):
            abort('Original feasibility main identity mismatch')
        token = METADATA_PROBE.set(True)
        try:
            return original_feasibility(agent)
        finally:
            METADATA_PROBE.reset(token)

    def refuse_other_auxiliary(*args, **kwargs):
        abort('Auxiliary calls require the actual native compression frame')

    auxiliary.call_llm = refuse_other_auxiliary
    auxiliary._create_openai_client = constructor
    auxiliary.resolve_provider_client = resolver
    compressor.call_llm = native_call
    conversation.check_compression_model_feasibility = actual_feasibility
