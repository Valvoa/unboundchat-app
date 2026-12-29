# SPDX-License-Identifier: MIT
"""Explicit evaluation-only virtual root backed by a real isolated workspace."""
from pathlib import Path

VIRTUAL_CHAT_V2 = 'virtual_chat_v2'


def validate_namespace(value):
    if value is not None and value != VIRTUAL_CHAT_V2:
        raise ValueError('Unsupported evaluation workspace namespace')
    return value


def task_namespace(task):
    qualification = task.get('qualification', {})
    if not isinstance(qualification, dict):
        raise ValueError('Invalid workspace namespace qualification')
    if 'workspace_namespace' in qualification and qualification['workspace_namespace'] is None:
        raise ValueError('Null workspace namespace is not an explicit contract')
    return validate_namespace(qualification.get('workspace_namespace'))


class WorkspaceNamespace:
    def __init__(self, workspace, mode=None):
        self.mode = validate_namespace(mode)
        workspace = Path(workspace).absolute()
        if self.mode and workspace.is_symlink():
            raise ValueError('Workspace alias cannot bind a symlink')
        self.workspace = workspace.resolve()

    def resolve(self, path):
        if not isinstance(path, str) or not path or '\x00' in path:
            raise ValueError('Invalid evaluation path')
        if self.mode and (path == '/chat' or path.startswith('/chat/')):
            # Only a directory's single trailing separator is equivalent.
            canonical = path[:-1] if path.endswith('/') else path
            relative = canonical.removeprefix('/chat').removeprefix('/')
            parts = relative.split('/') if relative else []
            if '\\' in path or '//' in path or any(part in {'', '.', '..'} for part in parts):
                raise ValueError('Noncanonical virtual workspace path')
            target = self.workspace
            for part in parts:
                target /= part
                if target.is_symlink():
                    raise ValueError('Virtual workspace symlink traversal refused')
            actual = target.resolve()
            if path.endswith('/') and not actual.is_dir():
                raise ValueError('Trailing separator requires an existing directory')
            if not actual.is_relative_to(self.workspace):
                raise ValueError('Virtual workspace escape refused')
            return actual
        value = Path(path)
        target = value if value.is_absolute() else self.workspace / value
        if self.mode:
            parts = path[1:].split('/') if value.is_absolute() else path.split('/')
            if '\\' in path or any(part in {'', '.', '..'} for part in parts):
                raise ValueError('Noncanonical workspace path')
            if target.is_relative_to(self.workspace):
                current = self.workspace
                for part in target.relative_to(self.workspace).parts:
                    current /= part
                    if current.is_symlink():
                        raise ValueError('Workspace symlink traversal refused')
        return target.resolve()

    def mounts(self):
        if self.mode is None:
            return []
        if not self.workspace.is_dir() or self.workspace.is_symlink():
            raise ValueError('Virtual workspace mount requires actual isolated directory')
        return ['--dir', '/chat', '--bind', str(self.workspace), '/chat']
