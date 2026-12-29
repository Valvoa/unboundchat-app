# SPDX-License-Identifier: MIT
"""Explicit evaluator-only callable projection; absent profile is unchanged."""
from functools import wraps

PROFILE = 'common_seven_tool_v1'
NAMES = frozenset(('execute_code', 'patch', 'read_file', 'search_files',
                   'web_extract', 'web_search', 'write_file'))


def validate_profile(manifest):
    if 'common_tool_profile' in manifest:
        raise ValueError('deprecated_original_common_tool_profile_key')
    if 'tool_availability_profile' not in manifest:
        return None
    if manifest['tool_availability_profile'] != PROFILE:
        raise ValueError('unknown_original_tool_availability_profile')
    return PROFILE


def require_name(name):
    if not isinstance(name, str) or name not in NAMES:
        raise ValueError('common_tool_profile_unavailable_name')


def checked_context(context):
    result = dict(context)
    if 'enabled_tools' in result and set(result['enabled_tools']) != NAMES:
        raise ValueError('common_tool_profile_context_scope')
    result['enabled_tools'] = sorted(NAMES)
    return result


def project_definitions(definitions, *, code_schema):
    selected = {}
    for definition in definitions:
        name = definition['function']['name']
        if name in NAMES:
            if name in selected:
                raise ValueError('common_tool_profile_duplicate_name')
            selected[name] = definition
    if set(selected) != NAMES:
        raise ValueError('common_tool_profile_missing_native_tool')
    selected['execute_code'] = dict(type='function', function=code_schema)
    return [selected[name] for name in sorted(NAMES)]


class ScopedDispatcher:
    def __init__(self, original):
        self.original = original

    def __getattr__(self, name):
        return getattr(self.original, name)

    def __call__(self, name, arguments, *args, **kwargs):
        require_name(name)
        return self.original(name, arguments, *args, **checked_context(kwargs))


def install(model_tools):
    """Install only in dedicated evaluator process, before native agent import."""
    from tools.code_execution_tool import build_execute_code_schema
    original = model_tools.get_tool_definitions

    @wraps(original)
    def definitions(*args, **kwargs):
        kwargs['skip_tool_search_assembly'] = True
        return project_definitions(original(*args, **kwargs),
            code_schema=build_execute_code_schema(NAMES - {'execute_code'}))

    model_tools.get_tool_definitions = definitions
    model_tools.handle_function_call = ScopedDispatcher(model_tools.handle_function_call)
