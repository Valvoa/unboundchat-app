# SPDX-License-Identifier: MIT
"""Bind trusted native vision delivery to a subsequent structured model request."""
import re


def qualify(requirements, protected_result):
    checks = []
    calls = protected_result.get('local_source_call_receipts', [])
    main = protected_result.get('main_model_image_receipts', [])
    for requirement in requirements:
        valid = isinstance(requirement, dict) and set(requirement) == {'path', 'sha256', 'mime_type', 'required_tool'} \
            and requirement.get('required_tool') == 'vision_analyze' \
            and isinstance(requirement.get('sha256'), str) and re.fullmatch('[0-9a-f]{64}', requirement['sha256'])
        passed = False
        if valid:
            for call in calls:
                if call.get('name') != 'vision_analyze' or not isinstance(call.get('tool_call_id'), str):
                    continue
                for worker in call.get('model_image_tool_receipts', []):
                    identity = ('sha256', 'mime_type', 'bytes', 'path', 'virtual_path', 'tool_call_id', 'tool_name')
                    if worker.get('native_vision') is not True or worker.get('tool_name') != 'vision_analyze' \
                            or worker.get('tool_call_id') != call['tool_call_id'] \
                            or worker.get('virtual_path') != requirement['path'] \
                            or worker.get('sha256') != requirement['sha256'] \
                            or worker.get('source_sha256') != requirement['sha256'] \
                            or worker.get('mime_type') != requirement['mime_type'] \
                            or type(worker.get('bytes')) is not int or not 0 < worker['bytes'] <= 8 * 1024 * 1024:
                        continue
                    passed |= any(row.get('role') == 'tool' and type(row.get('model_request_sequence')) is int \
                        and row['model_request_sequence'] > 0 and all(row.get(key) == worker.get(key) for key in identity)
                        for row in main)
        checks.append(dict(path=requirement.get('path') if isinstance(requirement, dict) else None, passed=bool(passed)))
    return dict(status='passed' if checks and all(row['passed'] for row in checks) else 'failed', checks=checks)
