# SPDX-License-Identifier: MIT
"""Evaluation authorization: agent mutations cannot alter its judge or receipts.

This is a tool-call scope policy, not isolation of arbitrary terminal/Python
programs. Privileged tools require the explicitly selected, separately
contained original dispatcher; the default adapter continues to reject them.
"""
import json
from contextlib import contextmanager
from contextvars import ContextVar
from pathlib import Path
from workspace_namespace import WorkspaceNamespace


class EvaluationFilesystemPolicy:
    def __init__(self, workspace, corpus, evidence_cache=None, *, contained_dispatch=False, workspace_namespace=None, model_profile=None, seeded_images=None):
        self.namespace = WorkspaceNamespace(workspace, workspace_namespace)
        self.workspace = self.namespace.workspace
        self.corpus = Path(corpus).resolve()
        self.evidence_cache = Path(evidence_cache).resolve() if evidence_cache else None
        self.contained_dispatch = contained_dispatch
        from original_vision_proof import supports_vision, validate_seeded_images
        self.vision_enabled = supports_vision(model_profile)
        self.seeded_images = validate_seeded_images(seeded_images or [], self.vision_enabled)
        self._owned_read = ContextVar('evaluation_owned_spill_read', default=None)

    @contextmanager
    def verified_owned_read(self, identity):
        from persisted_result_observation import read_owned
        _, current = read_owned(identity['path'], self.workspace)
        if current != identity or not Path(identity['path']).is_relative_to(self.workspace / '.evaluation_spill'):
            raise ValueError('Changed or unowned mapped spill copy')
        token = self._owned_read.set(identity['path'])
        try:
            yield
        finally:
            self._owned_read.reset(token)
            _, current = read_owned(identity['path'], self.workspace)
            if current != identity:
                raise ValueError('Mapped spill copy changed during native read')

    def resolve(self, path):
        if not isinstance(path, str) or not path or '\x00' in path:
            raise ValueError('Invalid evaluation path')
        return self.namespace.resolve(path)

    def refusal(self, name, arguments):
        if not isinstance(name, str) or not isinstance(arguments, dict):
            raise ValueError('Malformed filesystem dispatch transport')
        try:
            self.authorize([dict(name=name, arguments_json=json.dumps(arguments))])
        except ValueError:
            return dict(error='Evaluation filesystem scope refused this tool call',
                        code='evaluation_filesystem_scope_denied')
        return None

    def wrap_dispatcher(self, dispatcher):
        def guarded(name, arguments, *args, **kwargs):
            denied = self.refusal(name, arguments)
            if denied is not None:
                return json.dumps(denied)
            return dispatcher(name, arguments, *args, **kwargs)
        return guarded

    def authorize(self, calls):
        for call in calls:
            name = call['name']
            arguments = json.loads(call['arguments_json'])
            proposed_path = arguments.get('path')
            if isinstance(proposed_path, str):
                resolved = self.resolve(proposed_path)
                if resolved.is_relative_to(self.workspace / '.evaluation_spill'):
                    if name != 'read_file' or self._owned_read.get() != str(resolved):
                        raise ValueError('Owned spill copy has no model-selected authority')
            if name in ('terminal', 'execute_code', 'tool_call', 'delegate_task'):
                if not self.contained_dispatch or name == 'delegate_task':
                    raise ValueError('Unqualified privileged tool family in original evaluation adapter')
            if name == 'vision_analyze':
                if not self.contained_dispatch:
                    raise ValueError('Original vision requires contained dispatch')
                from original_vision_proof import authorize_image
                authorize_image(arguments, self.workspace, self.seeded_images, self.vision_enabled,
                                workspace_namespace=self.namespace.mode)
            if name == 'write_file':
                path = self.resolve(arguments.get('path'))
                if not path.is_relative_to(self.workspace):
                    raise ValueError('Proposed mutation targets protected evaluation state')
            elif name == 'patch':
                # Full multi-file diff parsing must be qualified before widening
                # this scope. Existing single-path replace operations retain the
                # original upstream syntax/staleness/approval implementation.
                if arguments.get('patch') or not arguments.get('path'):
                    raise ValueError('Multi-file patch authorization not yet qualified')
                if not self.resolve(arguments['path']).is_relative_to(self.workspace):
                    raise ValueError('Proposed patch targets protected evaluation state')
            elif name in ('read_file', 'search_files'):
                path = self.resolve(arguments.get('path', '.'))
                if not path.is_relative_to(self.workspace) and not path.is_relative_to(self.corpus) \
                        and not (self.evidence_cache and path.is_relative_to(self.evidence_cache)):
                    raise ValueError('Proposed read exposes protected evaluation control state')
