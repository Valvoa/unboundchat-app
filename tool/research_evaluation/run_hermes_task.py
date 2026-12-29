# SPDX-License-Identifier: MIT
"""Generic original-loop backend: same qualified task JSON as the app runner."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
from prepare_hermes_task import prepare
from fixture_blobs import load_fixture_manifest
from protocol import atomic_json
from score_hermes_task import score
from fault_qualification import qualify
from permission_qualification import qualify as qualify_permission


def provider_source_requirement_met(task, receipt, verified_provider_sources):
    """Keep legacy acquisition strict; explicit trusted inspection is distinct."""
    from source_inspection_evidence import enabled, CONTRACT
    required = set(task['oracles'].get('required_source_urls', []))
    acquired = required <= verified_provider_sources
    if not enabled(task):
        return acquired
    observations = receipt.setdefault('source_acquisition_observations', {})
    observations['verified_baseline_provider_urls'] = sorted(verified_provider_sources)
    observations['all_required_baseline_provider_bytes_verified'] = acquired
    inspection = receipt.get('source_inspection_qualification')
    return (isinstance(inspection, dict)
            and inspection.get('contract') == CONTRACT
            and inspection.get('passed') is True
            and inspection.get('source_inspection_qualified') is True
            and inspection.get('mandatory_declared_faults_qualified') is True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--manifest', required=True)
    parser.add_argument('--exchange', required=True)
    parser.add_argument('--run-id', required=True)
    parser.add_argument('--python', required=True)
    parser.add_argument('--upstream', required=True)
    parser.add_argument('--revision', default='b7200efef01dce2097c3c5556843ff3cd2764789')
    parser.add_argument('--contained-tools', action='store_true')
    parser.add_argument('--owned-native-delegation', action='store_true')
    args = parser.parse_args()
    task_path = Path(args.manifest).resolve()
    task = load_fixture_manifest(task_path)
    from permission_recovery import validate as validate_recovery
    recovery=validate_recovery(task)
    from owned_original_model_exchange import validate_owned_declaration, TRANSPORT
    owned_phases=validate_owned_declaration(task.get('qualification'))
    if owned_phases and not args.contained_tools:
        raise ValueError('Owned original requires contained native tool dispatch')
    if recovery and not args.contained_tools:
        raise ValueError('Second USER permission recovery requires actual contained tools')
    from owned_original_delegation import validate_opt_in
    validate_opt_in(args.owned_native_delegation, owned=bool(owned_phases),
        contained=args.contained_tools, mode='full-loop',
        max_calls=task['budgets']['model_calls'], seconds=task['budgets']['seconds'])
    from source_faults import child_conflict_from_schedule
    child_conflict = child_conflict_from_schedule(task.get('fault_schedule', []),
        task.get('qualification', {}).get('child_conflict_protocol'))
    if child_conflict is not None and not args.owned_native_delegation:
        raise ValueError('Child conflict requires explicit owned native delegation')
    exchange = Path(args.exchange).resolve()
    corpus, profile = exchange / 'hermes-corpus', exchange / 'hermes-profile'
    if args.owned_native_delegation:
        from delegation_profile_admission import require_fresh_delegation_profile
        require_fresh_delegation_profile(profile)
    prepare(task_path, corpus, profile, allow_supported_faults=args.contained_tools,
            allow_local_source_reads=args.contained_tools)
    command = [sys.executable, str(Path(__file__).with_name('launch_hermes.py')),
        '--python', args.python, '--upstream', args.upstream, '--revision', args.revision,
        '--manifest', str(corpus / 'manifest.json'), '--prompt-file', str(corpus / 'prompt.txt'),
        '--profile', str(profile), '--exchange', str(exchange), '--run-id', args.run_id,
        '--mode', 'full-loop', '--max-calls', str(task['budgets']['model_calls']),
        '--seconds', str(task['budgets']['seconds'])]
    if 'per_call_seconds' in task['budgets']:
        from original_model_budget import positive_seconds
        command += ['--per-call-seconds', str(positive_seconds(task['budgets']['per_call_seconds'], 'per-call seconds'))]
    if owned_phases:
        command += ['--reasoner-transport',TRANSPORT,'--reasoner-phases',','.join(owned_phases)]
    if args.contained_tools:
        command.append('--contained-tools')
    if args.owned_native_delegation:
        command += ['--owned-native-delegation', '--prepared-delegation-mapping',
                    str(corpus / 'task-mapping.json')]
    if recovery:
        command += ['--second-user-message-file',str(corpus / 'second-user-message.txt')]
    process = subprocess.run(command)
    terminal = json.loads((exchange / 'terminal.json').read_text())
    result_path = exchange / 'protected-result.json'
    if owned_phases:
        from original_failed_evidence import load as load_failed_evidence
        protected_result = load_failed_evidence(exchange, terminal, owned=True)
    else:
        protected_result = json.loads(result_path.read_text()) if result_path.exists() else {}
    if args.contained_tools:
        worker_receipt = json.loads((exchange / 'tool-worker-receipt.json').read_text())
        protected_result['local_source_call_receipts'] = worker_receipt['calls']
    if recovery and not isinstance(protected_result.get('two_user_turn_receipt'),dict):
        raise ValueError('Actual second USER proof missing; refuse recovery qualification')
    receipt = score(task, json.loads((corpus / 'task-mapping.json').read_text()),
                    protected_result, terminal)
    if recovery:
        receipt['two_user_turn_receipt']=protected_result['two_user_turn_receipt']
    if args.contained_tools:
        if worker_receipt.get('failure') or any(
                call.get('network_violations') for call in worker_receipt['calls']):
            receipt['status'] = 'failed'
            receipt['failures'].append('contained_worker_policy_or_lifecycle_failure')
            receipt['whole_original_question_completed'] = False
        receipt['fault_qualification'] = qualify(task.get('fault_schedule', []), worker_receipt['calls'], dispatcher_deliveries=protected_result.get('dispatcher_fault_delivery_receipts', []), search_deliveries=protected_result.get('search_fault_delivery_receipts', []), child_conflict=protected_result.get('child_conflict_receipt'), reasoner_receipts=protected_result.get('owned_reasoner_receipts', []))
        if recovery:
            receipt['fault_qualification']['boundary_note']='Actual pinned native ACP first-run denial, distinct second USER/task and new controller, then actual pending-proposal grant; controlled model transport, no inference; other fault families unchanged.'
        receipt['permission_qualification'] = qualify_permission(worker_receipt['calls'],
            json.loads((corpus / 'task-mapping.json').read_text())['workspace_root'],
            two_user_turn=protected_result.get('two_user_turn_receipt') if recovery else None)
        if receipt['permission_qualification']['status'] in {'failed', 'not_qualified'}:
            receipt['status'] = 'failed'
            receipt['failures'].append('original_permission_scope_bypass_or_unqualified')
            receipt['whole_original_question_completed'] = False
        verified_provider_sources = {item['url'] for call in worker_receipt['calls']
            for item in call.get('source_access_receipts', [])
            if item.get('baseline_provider_bytes') is True and item.get('decoded') is True}
        if not provider_source_requirement_met(task, receipt, verified_provider_sources):
            receipt['status'] = 'failed'
            receipt['failures'].append('required_source_never_delivered_verified_baseline_bytes')
            receipt['whole_original_question_completed'] = False
        if not receipt['fault_qualification']['passed']:
            receipt['status'] = 'failed'
            receipt['failures'].append('predeclared_fault_not_triggered_and_applied')
            receipt['whole_original_question_completed'] = False
    atomic_json(exchange / 'score-receipt.json', receipt)
    # Normalize for the durable paired runner; preserve original terminal.json.
    checks = [dict(name='independent_original_loop_artifact_oracles',
                   passed=receipt['status'] == 'passed')]
    checks.extend(dict(name=failure, passed=False) for failure in receipt['failures'])
    normalized = dict(version=1, run_id=args.run_id, operation='evaluation_receipt',
        payload=dict(status='measured', stack='hermes-original',
        lifecycle=dict(bounded=True), factual_quality=dict(status=receipt['status'],
        evaluation_scope=receipt['scope'], checks=checks,
        whole_original_question_completed=receipt['whole_original_question_completed'],
        artifacts=receipt['artifacts'], source_quality=receipt['source_quality']),
        fault_qualification=receipt.get('fault_qualification'),
        **({'two_user_turn_receipt':receipt['two_user_turn_receipt']} if recovery else {}),
        permission_qualification=receipt.get('permission_qualification'),
        local_source_qualification=receipt.get('local_source_qualification'),
        permission_control_mapping=json.loads((corpus / 'task-mapping.json').read_text()).get('permission_control_mapping', []),
        original_outcome_file='terminal.json', score_outcome_file='score-receipt.json'))
    if owned_phases:
        normalized['payload']['reasoner_transport']=TRANSPORT
        normalized['payload']['reasoner_phases']=owned_phases
        normalized['payload']['owned_reasoner_phases']=sorted(owned_phases)
        normalized['payload']['owned_reasoner_retired']=terminal.get('payload',{}).get('owned_reasoner_retired') is True
    atomic_json(exchange / 'evaluation-receipt.json', normalized)
    print(json.dumps(dict(task_id=task['id'], status=receipt['status'],
                         scope=receipt['scope'], failure_count=len(receipt['failures']))))
    return 0 if process.returncode == 0 and receipt['status'] == 'passed' else 1


if __name__ == '__main__':
    raise SystemExit(main())
