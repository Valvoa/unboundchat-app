# SPDX-License-Identifier: MIT
"""Declared frozen-source authorization; never expands fixture URL authority."""
import hashlib
import json

FINITE_BOUNDARY = 'finite_frozen_routes'
FINITE_SOURCE_CONTEXT = (
    'Frozen source boundary: only the exact supplied source URLs are available. '
    'Requests for other source URLs are refused without network access. '
    'Treat uncaptured evidence as unavailable and do not claim it was inspected.'
)


def validate_task(task):
    if 'source_boundary' not in task:
        return
    if (task['source_boundary'] != FINITE_BOUNDARY or task.get('autonomy') != 'ask_every_time'
            or not isinstance(task.get('permission_controls'), list)
            or not isinstance(task.get('source_routes'), list)):
        raise ValueError('Invalid declared finite source boundary')


def refusal(boundary, sources, name, arguments):
    if boundary is None:
        return None
    if boundary != FINITE_BOUNDARY:
        raise ValueError('Invalid original worker source boundary')
    if name != 'web_extract':
        return None
    if isinstance(arguments, str):
        try:
            arguments = json.loads(arguments)
        except ValueError:
            return None  # Original argument validation retains malformed calls.
    if not isinstance(arguments, dict) or not isinstance(arguments.get('urls'), list):
        return None
    urls = arguments['urls']
    if any(not isinstance(url, str) for url in urls):
        return None
    unknown = [url for url in urls if url not in sources]
    if not unknown:
        return None
    return {
        'result': json.dumps({'success': False, 'status': 'denied',
            'error': 'source_boundary_refusal', 'source_boundary': FINITE_BOUNDARY}),
        'receipt': {'kind': 'source_boundary_refusal', 'decision': 'deny',
            'boundary': FINITE_BOUNDARY, 'effective_permission_extent': 'exact_frozen_source_route_fence',
            'unknown_url_count': len(unknown),
            'unknown_url_sha256': [hashlib.sha256(url.encode()).hexdigest() for url in unknown],
            'original_dispatcher_called': False, 'network_attempted': False},
    }
