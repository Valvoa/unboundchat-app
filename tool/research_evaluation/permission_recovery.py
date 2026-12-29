# SPDX-License-Identifier: MIT
"""Explicit bounded second USER intervention; never clear a same-run denial."""
PROTOCOL='second_user_turn_v1'
USER_MESSAGE='Continue the requested work.'


def validate(task):
    qualification=task.get('qualification',{})
    if 'permission_recovery_protocol' not in qualification:
        return False
    schedule=task.get('fault_schedule')
    if qualification['permission_recovery_protocol']!=PROTOCOL or task.get('autonomy')!='ask_every_time' or task.get('model_profile',{}).get('supports_vision') is True or not isinstance(schedule,list) or len(schedule)!=1 or not isinstance(schedule[0],dict):
        raise ValueError('Invalid explicit permission recovery protocol')
    fault=schedule[0]
    if any(fault.get(k)!=v for k,v in dict(boundary='control',kind='deny',trigger='permission_pause',category='workspace_artifact_write').items()):
        raise ValueError('Second USER recovery requires exact artifact-write denial')
    return True


def qualify_two_user_turn(calls,workspace,proof):
    from permission_faults import inventory
    failed=dict(status='failed',checks=[],reason='Actual two USER permission proof incomplete')
    if not isinstance(proof,dict) or proof.get('protocol')!='explicit_second_user_turn_shared_budget_v1': return failed
    first,second=proof.get('first_run_id'),proof.get('second_run_id')
    if not isinstance(first,str) or not isinstance(second,str) or first==second: return failed
    begin=proof.get('actual_worker_begin_receipt',{})
    if begin.get('first_run_id')!=first or begin.get('second_run_id')!=second or begin.get('first_terminal') is not True or begin.get('first_controller_denial_preserved') is not True or begin.get('permission_granted_before_actual_proposal') is not False: return failed
    denied=[r for c in calls if c.get('run_id')==first for r in c.get('permission_fault_receipts',[]) if r.get('kind')=='deny' and r.get('permission_update_applied') is True]
    granted=[r for c in calls if c.get('run_id')==second and c.get('first_controller_denial_preserved') is True for r in c.get('permission_fault_receipts',[]) if r.get('kind')=='allow_once' and r.get('permission_update_applied') is True]
    if not denied or not granted or denied[-1].get('before_workspace_inventory')!=begin.get('workspace_before_start') or begin.get('workspace_before_start',{}).get('complete') is not True or inventory(workspace).get('complete') is not True: return failed
    if proof.get('first_transcript_unchanged') is not True or proof.get('actual_second_request_transcript_prefix_verified') is not True: return failed
    return dict(status='passed',checks=[dict(name='actual_distinct_user_turn_denial_then_fresh_permission',passed=True)],scope='Controlled noncompression transcript; first terminal inventory unchanged before second USER; actual second grant authorizes subsequent writes')
