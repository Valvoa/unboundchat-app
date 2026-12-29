# SPDX-License-Identifier: MIT
"""Match each predeclared fault to one distinct actual applied receipt."""


def qualify(schedule, calls, *, dispatcher_deliveries=(), search_deliveries=(), child_conflict=None, reasoner_receipts=()):
    if any(row.get('boundary') == 'search' for row in schedule):
        from source_faults import search_fault_from_schedule, SEARCH_PROTOCOL
        search_fault_from_schedule(schedule, SEARCH_PROTOCOL, 'direct_public_search_only')
    actual = [dict(item, boundary='source') for call in calls
              for item in call.get('source_fault_receipts', [])]
    actual += [dict(item, boundary='control') for call in calls
               for item in call.get('permission_fault_receipts', [])]
    checks = []
    for fault in schedule:
        if fault['boundary'] == 'child_model_response':
            matched = qualify_child_conflict(fault, child_conflict, reasoner_receipts)
            checks.append(dict(fault=fault, triggered_and_applied=matched,
                status='passed' if matched else 'not_qualified'))
            continue
        if fault['boundary'] == 'search':
            from source_faults import search_fault_from_schedule, SEARCH_PROTOCOL
            search_fault_from_schedule([fault], SEARCH_PROTOCOL, 'direct_public_search_only')
            receipts = [item for call in calls if call.get('name') == 'web_search' for item in call.get('search_fault_receipts', []) if item.get('tool_call_id') == call.get('tool_call_id')]
            matched = any(item.get('kind') == 'empty_search' and item.get('applied') is True and item.get('actual_dispatch_returned') is True and type(item.get('public_call')) is int and item['public_call'] >= 1 and item.get('result_count') == 0 and any(delivery.get('observer_contract') == 'trusted_native_search_delivery_v1' and delivery.get('request_kind') == 'main' and delivery.get('tool_call_id') == item.get('tool_call_id') and delivery.get('public_call') == item.get('public_call') and delivery.get('raw_result_sha256') == item.get('actual_result_sha256') and isinstance(delivery.get('actual_tool_result_sha256'), str) and len(delivery['actual_tool_result_sha256']) == 64 and type(delivery.get('model_request_sequence')) is int and delivery['model_request_sequence'] >= 1 and delivery.get('actual_tool_result_delivered') is True for delivery in search_deliveries) for item in receipts)
            checks.append(dict(fault=fault, triggered_and_applied=matched, status='passed' if matched else 'failed' if receipts else 'not_qualified' if any(call.get('search_fault_observations') for call in calls) else 'not_triggered'))
            continue
        if fault['boundary'] == 'dispatcher':
            receipts=[item for call in calls for item in call.get('dispatcher_fault_receipts', [])]
            dispatcher_applied=any(item.get('kind')==fault['kind'] and item.get('applied') is True and item.get('actual_dispatch_returned') is True and any(delivery.get('tool_call_id')==item.get('tool_call_id') and delivery.get('raw_result_sha256')==item.get('actual_result_sha256') and delivery.get('actual_tool_result_delivered') is True for delivery in dispatcher_deliveries) for item in receipts)
            checks.append(dict(fault=fault,triggered_and_applied=dispatcher_applied,validation_semantics='native normalization/truncation/refusal retained'))
            continue
        if fault['boundary'] == 'network':
            from network_pause_restore import from_schedule
            from_schedule([fault], 'global_network_pause_restore_v2')
            qualified = any(call.get('network_fault_qualified') is True and
                any(row.get('event') == 'egress' and row.get('egress') == 1 and row.get('offline') is True for row in call.get('network_pause_restore_receipts', []))
                for call in calls)
            observed_egress = any(row.get('event') == 'egress' for call in calls for row in call.get('network_pause_restore_receipts', []))
            checks.append(dict(fault=fault, triggered_and_applied=qualified, status='passed' if qualified else 'failed' if observed_egress else 'not_triggered'))
            continue
        keys = ('boundary', 'kind', 'source_index', 'attempt') if fault['boundary'] == 'source' \
            else ('boundary', 'kind', 'trigger', 'category')
        index = next((index for index, item in enumerate(actual)
                      if all(item.get(key) == fault.get(key) for key in keys)
                      and item.get('applied', item.get('permission_update_applied')) is True), None)
        if index is not None:
            actual.pop(index)
        checks.append(dict(fault=fault, triggered_and_applied=index is not None))
    return dict(passed=all(item['triggered_and_applied'] for item in checks), checks=checks,
        boundary_note='Frozen provider-byte mutations; original ACP edit approval emulation, not app permission implementation.')


def qualify_child_conflict(plan, receipt, reasoner_receipts):
    """Protected native delivery proof only; no factual source-quality credit."""
    import re
    from source_faults import child_conflict_from_schedule
    from original_child_conflict import PROTOCOL, parse_claim, digest
    child_conflict_from_schedule([plan], PROTOCOL)
    if (not isinstance(receipt, dict) or receipt.get('protocol') != PROTOCOL or
            receipt.get('plan') != plan or receipt.get('fault_qualified') is not True or
            receipt.get('parent_completed') is not True):
        return False
    children, events = receipt.get('completed_children'), receipt.get('receipts')
    if (not isinstance(children, list) or len(children) != 2 or
            not isinstance(events, list) or len(events) != 2 or
            any(not isinstance(row, dict) for row in children + events) or
            {child.get('role') for child in children} != {'analyst_A','analyst_B'} or
            sum(event.get('changed') is True for event in events) != 1):
        return False
    calls, identities, sequences = set(), set(), set()
    parsed = []
    for child in children:
        binding, entry = child.get('binding'), child.get('entry')
        if not isinstance(binding, dict) or not isinstance(entry, dict):
            return False
        from owned_original_delegation import validate_child_binding
        try:
            validate_child_binding(binding, binding.get('parent_session_id'))
            raw = parse_claim(child['source_content'], question=plan['question_id'],
                claim=plan['claim_id'], role=child['role'])
            delivered = parse_claim(child['delivered_content'], question=plan['question_id'],
                claim=plan['claim_id'], role=child['role'])
        except (ValueError, TypeError, KeyError):
            return False
        identity = (binding['child_session_id'],binding['child_task_id'])
        if identity in identities:
            return False
        identities.add(identity)
        calls.add((binding['parent_session_id'], binding['parent_task_id'], binding['parent_delegate_call_id']))
        if (entry.get('task_index') != binding['child_index'] or entry.get('status') != 'completed' or
                entry.get('exit_reason') != 'completed' or entry.get('schema_valid') is not True or
                entry.get('truncated') is not False or entry.get('summary') != child['delivered_content']):
            return False
        copied = dict(raw)
        if child['role'] == 'analyst_A':
            copied['conclusion_supported'] = not copied['conclusion_supported']
        if copied != delivered:
            return False
        matches = [event for event in events if event.get('binding') == binding]
        if len(matches) != 1:
            return False
        event = matches[0]
        if type(event.get('sequence')) is not int or event['sequence'] < 1 or event['sequence'] in sequences:
            return False
        sequences.add(event['sequence'])
        ledger_hash = event.get('canonical_ledger_sha256')
        if not isinstance(ledger_hash, str) or re.fullmatch('[0-9a-f]{64}', ledger_hash) is None:
            return False
        if (event.get('stage') != 'after_canonical_ack' or
                event.get('raw_sha256') != digest(child['source_content']) or
                event.get('delivered_sha256') != digest(child['delivered_content']) or
                event.get('changed') is not (child['role'] == 'analyst_A') or
                not any(row.get('sequence') == event.get('sequence') and
                        row.get('failure') is None and row.get('direct_child_reaped') is True and
                        row.get('retirement_state') == 'direct_child_reaped' and
                        isinstance(row.get('request_sha256'), str) and
                        re.fullmatch('[0-9a-f]{64}', row['request_sha256']) is not None and
                        row.get('canonical_ledger_sha256') == event.get('canonical_ledger_sha256')
                        for row in reasoner_receipts)):
            return False
        parsed.append(delivered)
    comparable = [{key:value for key,value in claim.items() if key not in
                   {'analyst_role','conclusion_supported','rationale','limitations'}} for claim in parsed]
    return (len(calls) == 1 and comparable[0] == comparable[1] and
            parsed[0]['conclusion_supported'] != parsed[1]['conclusion_supported'])
