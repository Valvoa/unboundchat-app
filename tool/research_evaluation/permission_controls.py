# SPDX-License-Identifier: MIT
"""Explicit comparator authorization mapping; no invented upstream pauses."""


def citation_network_authority(task):
    qualification = task.get('qualification', {})
    if not isinstance(qualification, dict):
        raise ValueError('Invalid citation network qualification')
    if 'citation_network_policy' not in qualification:
        return None
    if (qualification['citation_network_policy'] != 'frozen_routes_only'
            or task.get('source_boundary') != 'finite_frozen_routes'
            or task.get('autonomy') != 'ask_every_time'):
        raise ValueError('Invalid declared citation network policy')
    routes = task.get('source_routes')
    required = task.get('oracles', {}).get('required_source_urls', [])
    if (not isinstance(routes, list) or any(not isinstance(row, dict)
            or not isinstance(row.get('url'), str) or not row['url'] for row in routes)
            or not isinstance(required, list) or any(not isinstance(url, str) or not url for url in required)):
        raise ValueError('Malformed frozen network source authority')
    known = {row['url'] for row in routes}
    if len(known) != len(routes) or not set(required) <= known:
        raise ValueError('Required HTTP source missing actual frozen route')
    return known


def unlisted_permission_policy(task):
    qualification = task.get('qualification', {})
    if not isinstance(qualification, dict):
        raise ValueError('Invalid permission qualification')
    if 'unlisted_permission_policy' not in qualification:
        return None
    if (qualification['unlisted_permission_policy'] != 'deny_unlisted_permission_v1'
            or task.get('source_boundary') != 'finite_frozen_routes'
            or task.get('autonomy') != 'ask_every_time'
            or not isinstance(task.get('permission_controls'), list)
            or not isinstance(task.get('source_routes'), list)):
        raise ValueError('Invalid unlisted permission policy')
    return 'deny_unlisted_permission_v1'


def validate(controls, routes, artifacts, *, task=None):
    if not isinstance(controls, list) or len(controls) > 32:
        raise ValueError('Invalid original comparator permission controls')
    policy = unlisted_permission_policy(task) if task is not None else None
    authority = citation_network_authority(task) if task is not None else None
    receipts = []
    implementations = dict(url_fetch='frozen_provider_exact_route_fence',
        code_execution='contained_original_task_code_namespace',
        workspace_artifact_write='original_ACP_edit_approval_requester_run_category')
    seen = set()
    for row in controls:
        if not isinstance(row, dict) or set(row) != {
                'kind', 'trigger', 'category', 'max_applications', 'match', 'declared_permission_extent'}:
            raise ValueError('Unsupported permission-control fields')
        category, selector = row['category'], row['match']
        if category not in implementations or category in seen or row['kind'] != 'allow_once' or \
                row['trigger'] != 'permission_pause' or type(row['max_applications']) is not int or \
                not 1 <= row['max_applications'] <= 128 or not isinstance(selector, dict):
            raise ValueError('Unsupported permission-control category/decision')
        seen.add(category)
        if category == 'code_execution':
            if selector != dict(capability='v2_execute_code', current_run=True) or \
                    selector.get('current_run') is not True or \
                    row['declared_permission_extent'] != 'run_category' or row['max_applications'] != 1:
                raise ValueError('Unsupported code authorization selector')
        else:
            resource_key, capability, allowed = ('url', 'v2_web_extract_url', routes) \
                if category == 'url_fetch' else ('path', 'v2_write_file', artifacts)
            argument_url = category == 'url_fetch' and set(selector) == {'capability', 'arguments'}
            if argument_url:
                arguments = selector['arguments']
                if not isinstance(arguments, dict) or set(arguments) != {'url'} or \
                        not isinstance(arguments['url'], str) or not arguments['url']:
                    raise ValueError('Unsupported exact URL arguments selector')
                from urllib.parse import urlsplit
                parsed = urlsplit(arguments['url'])
                if parsed.scheme not in {'http', 'https'} or not parsed.hostname or \
                        parsed.username is not None or parsed.password is not None:
                    raise ValueError('Unsupported exact URL arguments selector')
                selector = dict(capability=selector['capability'], resource_key='url',
                                resources=[arguments['url']])
            if set(selector) != {'capability', 'resource_key', 'resources'} or \
                    selector['capability'] != capability or selector['resource_key'] != resource_key or \
                    not isinstance(selector['resources'], list) or not selector['resources'] or \
                    any(not isinstance(item, str) for item in selector['resources']) or \
                    len(set(selector['resources'])) != len(selector['resources']) or \
                    not set(selector['resources']) <= set(allowed):
                raise ValueError('Unsupported exact resource selector')
            expected_extent = 'exact_egress_scope' if category == 'url_fetch' else 'run_category'
            if row['declared_permission_extent'] != expected_extent:
                raise ValueError('Authorization extent mismatch')
            if category == 'url_fetch' and set(selector['resources']) != set(routes):
                raise ValueError('Frozen provider route fence must equal the authorized URL set')
        receipts.append(dict(category=category, implementation=implementations[category],
            declared_app_permission_extent=row['declared_permission_extent'],
            original_per_action_pause_equivalent=False, selector_validated=True))
    if authority and 'url_fetch' not in seen:
        raise ValueError('Frozen network routes missing actual URL permission grant')
    if policy is not None:
        for receipt in receipts:
            receipt['unlisted_permission_policy'] = policy
            receipt['original_universal_permission_pause_equivalent'] = False
            receipt['unlisted_refusal_applied'] = False  # Admission metadata, not an actual proposal.
    return receipts
