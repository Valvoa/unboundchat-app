# SPDX-License-Identifier: MIT
"""Opt-in trusted native write witnesses; never infer execution from stdout."""
import re

CONTRACT = 'native_nested_required_tools_v1'


def validate_contract(qualification):
    if 'required_tool_contract' in qualification and qualification['required_tool_contract'] != CONTRACT:
        raise ValueError('evaluation_nested_required_tools_contract')
    return qualification.get('required_tool_contract') == CONTRACT


def install(*, workspace_namespace=None, workspace=None):
    from tools.file_operations import ShellFileOperations
    import local_source_observer as reads
    from workspace_namespace import WorkspaceNamespace
    namespace = WorkspaceNamespace(workspace, workspace_namespace) if workspace_namespace else None
    receipts = []
    original = ShellFileOperations.write_file

    def observed(self, path, content, pre_content=None):
        with reads._dispatch_lock:
            parent = dict(reads._active_dispatch or {})
        if parent.get('parent_tool') != 'execute_code' or not valid_sha(parent.get('parent_code_sha256')):
            return original(self, path, content, pre_content=pre_content)
        try:
            before = reads.snapshot(path)
        except (TypeError, OSError, ValueError):
            before = None
        result = original(self, path, content, pre_content=pre_content)
        if result.error:
            return result
        failure = None
        try:
            after = reads.snapshot(path)
            if after is not None and namespace is not None:
                after['path'] = str(namespace.resolve(path))
            if after is not None and (before is None or before['identity'] != after['identity']):
                receipts.append(dict(contract=CONTRACT, native_operation='original_file_operations.write_file',
                    arguments_sha256=reads.arguments_sha256(dict(path=path, content=content, pre_content=pre_content)),
                    requested_path=str(path), committed=after, successful=True, **parent))
                return result
        except (TypeError, OSError, ValueError) as error:
            failure = type(error).__name__
        receipts.append(dict(contract=CONTRACT, native_operation='original_file_operations.write_file',
            successful=False, witness_status='unavailable_after_native_write',
            failure_type=failure or 'UnstableMissingOrOversizedIdentity', **parent))
        return result
    ShellFileOperations.write_file = observed
    return receipts


def qualified_tools(calls):
    from local_source_observer import snapshot
    tools = set()
    if not isinstance(calls, list):
        return tools
    identities = [call.get('tool_call_id') for call in calls if isinstance(call, dict)]
    for call in calls:
        if not isinstance(call, dict):
            continue
        dispatch = call.get('native_source_dispatch_receipt')
        if not isinstance(dispatch, dict) or dispatch.get('name') != 'execute_code' or \
                dispatch.get('successful') is not True or dispatch.get('original_dispatcher_called') is not True or \
                dispatch.get('arguments_match_input') is not True or not valid_sha(dispatch.get('code_sha256')) or not valid_sha(dispatch.get('arguments_sha256')) or identities.count(call.get('tool_call_id')) != 1:
            continue
        writes = call.get('native_write_receipts', [])
        if not isinstance(writes, list) or len(writes) > 50:
            continue
        for write in writes:
            if not isinstance(write, dict) or write.get('contract') != CONTRACT or \
                    write.get('native_operation') != 'original_file_operations.write_file' or \
                    write.get('successful') is not True or not valid_sha(write.get('arguments_sha256')) or write.get('parent_tool') != 'execute_code' or \
                    write.get('parent_tool_call_id') != call.get('tool_call_id') or \
                    write.get('parent_code_sha256') != dispatch.get('code_sha256') or \
                    write.get('parent_arguments_sha256') != dispatch.get('arguments_sha256'):
                continue
            committed = write.get('committed')
            if not valid_commit(committed):
                continue
            if snapshot(committed['path']) == committed:
                tools.add('write_file')
    return tools


def valid_sha(value):
    return isinstance(value, str) and re.fullmatch(r'[0-9a-f]{64}', value) is not None


def valid_commit(value):
    return isinstance(value, dict) and set(value) == {'path','sha256','identity','bytes'} and isinstance(value.get('path'), str) and valid_sha(value.get('sha256')) and type(value.get('bytes')) is int and 0 <= value['bytes'] <= 8*1024*1024 and isinstance(value.get('identity'), list) and len(value['identity']) == 4 and all(type(x) is int and x >= 0 for x in value['identity'])


def validate_worker_writes(value):
    if not isinstance(value, list) or len(value) > 50:
        raise ValueError('Invalid trusted native write sideband')
    for row in value:
        if not isinstance(row, dict) or row.get('contract') != CONTRACT or row.get('native_operation') != 'original_file_operations.write_file' or type(row.get('successful')) is not bool or not isinstance(row.get('parent_tool_call_id'), str) or not valid_sha(row.get('parent_code_sha256')) or not valid_sha(row.get('parent_arguments_sha256')):
            raise ValueError('Invalid trusted native write lineage')
        if row['successful'] and (not valid_commit(row.get('committed')) or not valid_sha(row.get('arguments_sha256'))):
            raise ValueError('Invalid trusted native write commit')
    return value
