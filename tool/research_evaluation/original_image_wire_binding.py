# SPDX-License-Identifier: MIT
"""Standalone future binding proposal; not wired into frozen runtime helpers.

The caller must supply independently observed worker receipts via the trusted
parent channel. Model-authored text and tool-name claims are never receipts.
"""
from original_vision_proof import decoded_image, validate_seeded_images


def bind(messages, *, enabled, seeded_images, trusted_calls, sequence):
    validate_seeded_images(seeded_images, enabled)
    if type(sequence) is not int or sequence < 1 or not isinstance(trusted_calls, list):
        raise ValueError('Invalid image binding qualification input')
    calls = {}
    for call in trusted_calls:
        if call.get('name') != 'vision_analyze':
            continue
        identity = call.get('tool_call_id')
        if not isinstance(identity, str) or not identity or identity in calls:
            raise ValueError('Invalid trusted vision call identity')
        calls[identity] = call
    receipts = []
    seen = set()
    for message in messages:
        if not isinstance(message, dict) or not isinstance(message.get('content'), list):
            continue
        images = [image for part in message['content'] if (image := decoded_image(part)) is not None]
        if not images:
            continue
        identity = message.get('tool_call_id')
        if (not enabled or message.get('role') != 'tool' or identity not in calls
                or identity in seen or len(images) != 1
                or message.get('name', 'vision_analyze') != 'vision_analyze'
                or message.get('tool_name', 'vision_analyze') != 'vision_analyze'):
            raise ValueError('Outgoing image lacks independently observed vision binding')
        seen.add(identity)
        image = images[0]
        candidates = []
        for worker in calls[identity].get('model_image_tool_receipts', []):
            descriptor = next((row for row in seeded_images
                if row['path'] == worker.get('path') and row['virtual_path'] == worker.get('virtual_path')
                and all(row[key] == image[key] for key in ('sha256', 'mime_type', 'bytes'))), None)
            if (descriptor is not None and worker.get('tool_call_id') == identity
                    and worker.get('tool_name') == 'vision_analyze' and worker.get('native_vision') is True
                    and worker.get('source_sha256') == descriptor['sha256']
                    and all(worker.get(key) == image[key] for key in ('sha256', 'mime_type', 'bytes'))):
                candidates.append(worker)
        if len(candidates) != 1:
            raise ValueError('Outgoing image differs from actual seeded vision result')
        worker = candidates[0]
        receipts.append(dict(**image, role='tool', tool_name='vision_analyze',
            tool_call_id=identity, model_request_sequence=sequence,
            path=worker['path'], virtual_path=worker['virtual_path']))
    return receipts
