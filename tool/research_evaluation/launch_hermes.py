# SPDX-License-Identifier: MIT
"""Launch an original upstream bridge in mandatory Linux isolation (no model API)."""
import argparse
from pathlib import Path
import subprocess
import re
import os
import signal
import json
import time
from protocol import atomic_json
from isolation import sandbox_command, verify_sandbox_code, write_isolated_config
from delegation_profile_admission import (
    require_fresh_delegation_profile, require_prepared_delegation_profile)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--python', required=True)
    parser.add_argument('--upstream', required=True)
    parser.add_argument('--revision', default='b7200efef01dce2097c3c5556843ff3cd2764789')
    parser.add_argument('--manifest', required=True)
    parser.add_argument('--prompt-file', required=True)
    parser.add_argument('--second-user-message-file')
    parser.add_argument('--profile', required=True)
    parser.add_argument('--exchange', required=True)
    parser.add_argument('--run-id', required=True)
    parser.add_argument('--mode', choices=('tools', 'full-loop', 'setup-only'), default='tools')
    parser.add_argument('--max-calls', type=int, default=24)
    parser.add_argument('--seconds', type=float)
    parser.add_argument('--per-call-seconds', type=float)
    parser.add_argument('--contained-tools', action='store_true')
    parser.add_argument('--owned-native-delegation', action='store_true')
    parser.add_argument('--prepared-delegation-mapping')
    parser.add_argument('--reasoner-transport')
    parser.add_argument('--reasoner-phases')
    args = parser.parse_args()
    from owned_original_model_exchange import TRANSPORT, validate_owned_declaration
    owned_phases=validate_owned_declaration(dict(reasoner_transport=args.reasoner_transport,
        **({'reasoner_phases':args.reasoner_phases.split(',')} if args.reasoner_phases is not None else {})))
    if args.reasoner_transport is not None and not owned_phases:
        parser.error('Explicit launcher transport must be owned v6')
    if owned_phases and (not args.contained_tools or args.mode=='tools'):
        parser.error('Owned original requires contained native loop')
    if not re.fullmatch('[0-9a-f]{40}', args.revision):
        parser.error('Immutable full upstream revision required')
    from original_model_budget import positive_seconds
    try:
        outer_seconds = 1800.0 if args.seconds is None else positive_seconds(args.seconds, 'whole seconds')
        per_call = (300.0 if args.seconds is not None else None) if args.per_call_seconds is None else positive_seconds(args.per_call_seconds, 'per-call seconds')
    except ValueError as error:
        parser.error(str(error))
    from owned_original_delegation import validate_opt_in
    try:
        validate_opt_in(args.owned_native_delegation, owned=bool(owned_phases),
            contained=args.contained_tools, mode=args.mode,
            max_calls=args.max_calls, seconds=args.seconds)
    except ValueError as error:
        parser.error(str(error))
    deadline = time.monotonic() + outer_seconds
    revision = subprocess.check_output(['git', '-C', args.upstream, 'rev-parse', 'HEAD'], text=True).strip()
    if revision != args.revision:
        parser.error('Original upstream HEAD does not match approved immutable revision')
    if subprocess.call(['git', '-C', args.upstream, 'diff', '--quiet', 'HEAD']):
        parser.error('Original upstream tracked source is modified')
    untracked = subprocess.check_output(['git', '-C', args.upstream, 'ls-files',
        '--others', '--exclude-standard'], text=True).strip()
    if untracked:
        parser.error('Original upstream checkout contains unreviewed untracked files')
    manifest = json.loads(Path(args.manifest).read_text())
    from source_faults import child_conflict_from_schedule
    child_conflict = child_conflict_from_schedule(manifest.get('fault_schedule', []),
        manifest.get('child_conflict_protocol'))
    if child_conflict is not None and not args.owned_native_delegation:
        parser.error('Child conflict requires explicit owned native delegation')
    from workspace_namespace import validate_namespace
    namespace = validate_namespace(manifest.get('workspace_namespace'))
    from original_vision_proof import supports_vision, validate_seeded_images
    vision_enabled = supports_vision(manifest.get('model_profile'))
    validate_seeded_images(manifest.get('seeded_images', []), vision_enabled)
    if vision_enabled and (not args.contained_tools or args.mode == 'tools'):
        parser.error('Original vision requires contained full-loop dispatch')
    if args.owned_native_delegation:
        if args.prepared_delegation_mapping:
            require_prepared_delegation_profile(args.profile,
                args.prepared_delegation_mapping, args.manifest)
        else:
            require_fresh_delegation_profile(args.profile)
    elif args.prepared_delegation_mapping:
        parser.error('Prepared delegation requires explicit owned native delegation')
    write_isolated_config(args.profile, supports_vision=vision_enabled, model_profile=manifest.get('model_profile'))
    if args.owned_native_delegation:
        # Explicit finite graph profile; native default two-child one-shot cap stays intact.
        config_path = Path(args.profile) / 'config.yaml'
        config = json.loads(config_path.read_text())
        config['delegation'] = dict(max_spawn_depth=1, orchestrator_enabled=False)
        # This finite owned profile advertises main/compression only. Opening
        # native session SQLite must not enable an undeclared title request.
        config.setdefault('auxiliary', {})['title_generation'] = dict(enabled=False)
        config_path.write_text(json.dumps(config))
    command = sandbox_command(args.python, args.upstream, Path(args.manifest).parent,
        args.profile, args.exchange, [str(Path(__file__).with_name('original_hermes_bridge.py')),
        '--manifest', args.manifest, '--prompt-file', args.prompt_file,
        '--run-id', args.run_id, '--mode', args.mode, '--max-calls', str(args.max_calls)], workspace_namespace=namespace)
    if args.owned_native_delegation:
        command += ['--owned-native-delegation']
        index = command.index('--chdir')
        command[index:index] = ['--setenv', 'HERMES_SINGLE_QUERY_SESSION', '1']
    if args.second_user_message_file:
        candidate=Path(args.second_user_message_file)
        if not args.contained_tools or args.mode != 'full-loop' or candidate.is_symlink() or not candidate.resolve().is_relative_to(Path(args.manifest).parent.resolve()) or candidate.stat().st_size>65536:
            parser.error('Second user turn requires bounded corpus input and contained actual loop')
        command += ['--second-user-message-file', str(candidate.resolve())]
    if args.seconds is not None:
        command += ['--seconds', str(args.seconds), '--deadline', str(deadline)]
    if per_call is not None:
        command += ['--per-call-seconds', str(per_call)]
    if owned_phases:
        command += ['--reasoner-transport',TRANSPORT,'--reasoner-phases',','.join(owned_phases)]
    broker = None
    worker = None
    publication = None
    broker_input = None
    process = None
    native_identity = None
    primary_failure = None
    pending_terminal = None
    graph_retirement_deadline = None
    try:
        if args.contained_tools:
            from tool_worker_client import OriginalToolWorker
            from tool_broker import ParentToolBroker
            profile = Path(args.profile).resolve()
            worker_profile = profile.parent / (profile.name + '-tool-worker')
            from owned_spill_publication import OwnedSpillPublication
            publication = OwnedSpillPublication(profile.parent / (profile.name + '-registered-spill-publication'),
                                                profile / 'cache/spillover')
            worker = OriginalToolWorker(args.python, args.upstream,
                Path(args.manifest).parent, worker_profile, manifest,
                workspace=profile / 'workspace', revision=args.revision, owned_retirement=bool(owned_phases), spill_publication=publication,
                delegation_root_task_id=args.run_id if args.owned_native_delegation else None)
            from filesystem_policy import EvaluationFilesystemPolicy
            filesystem_policy = EvaluationFilesystemPolicy(profile / 'workspace',
                Path(args.manifest).parent, worker_profile / 'cache/web',
                contained_dispatch=True, workspace_namespace=namespace,
                model_profile=manifest.get('model_profile'),
                seeded_images=manifest.get('seeded_images', []))
            broker = ParentToolBroker(worker, filesystem_policy=filesystem_policy, spill_publication=publication)
            # Bubblewrap preserves standard descriptors. A dedicated duplex socket
            # occupies stdin; no interactive input is supplied in this harness.
            broker_input = broker.child
            index = command.index('--chdir')
            command[index:index] = ['--setenv', 'UNBOUND_HERMES_TOOL_BROKER_FD', '0',
                '--setenv', 'UNBOUND_HERMES_TOOL_CACHE', str(worker_profile / 'cache/web')]
            command += ['--toolsets', 'web,file,terminal,code_execution' + (',vision' if vision_enabled else '') + (',delegation' if args.owned_native_delegation else '')]
            broker.start()
        verify_sandbox_code(command)
        process = subprocess.Popen(command, start_new_session=True, stdin=broker_input)
        from native_parent_owner import identity
        native_identity = identity(process.pid)
        return process.wait(timeout=max(0, deadline - time.monotonic()))
    except subprocess.TimeoutExpired as error:
        primary_failure = error
        if process is None:
            raise
        graph_retirement_deadline=time.monotonic()+5 if owned_phases else None
        preliminary_error=None
        if owned_phases:
            from owned_original_model_exchange import retire_launcher_requests
            try:
                retire_launcher_requests(args.exchange,args.run_id,owned_phases,
                    max_calls=args.max_calls,deadline=graph_retirement_deadline,cancel_only=True)
            except BaseException as error:
                preliminary_error=error
        # 0, 1, negatives, bool and mocks are never a group this launcher owns.
        if type(process.pid) is int and process.pid > 1:
            os.killpg(process.pid, signal.SIGKILL)
        process.wait()
        if owned_phases:
            from owned_original_model_exchange import retire_launcher_requests
            try:
                if preliminary_error is not None: raise preliminary_error
                receipts=retire_launcher_requests(args.exchange,args.run_id,owned_phases,
                    max_calls=args.max_calls,deadline=graph_retirement_deadline)
            except BaseException as error:
                atomic_json(Path(args.exchange)/'protected-retained-owner.json',dict(
                    run_id=args.run_id,transport=TRANSPORT,failure_type=type(error).__name__,
                    terminal_published=False,native_executor_reaped=True,
                    retirement_allowance_seconds=5))
                return 1
            pending_terminal=dict(version=1,
                run_id=args.run_id,operation='terminal',payload=dict(status='failed',
                failure='isolated_executor_wall_clock_budget_exceeded',owned_reasoner_retired=True,
                owned_reasoner_receipts=receipts,native_executor_reaped=True,
                native_graceful_retirement=False,retirement_allowance_seconds=5))
            return 1
        atomic_json(Path(args.exchange) / 'terminal.json', dict(version=1,
            run_id=args.run_id, operation='terminal', payload=dict(status='failed',
            failure='isolated_executor_wall_clock_budget_exceeded')))
        return 1
    except BaseException as error:
        primary_failure = error
        raise
    finally:
        from startup_tool_graph import settle_tool_graph
        try:
            graph_retirement_deadline = graph_retirement_deadline or time.monotonic() + 5
            if process is not None:
                from native_parent_owner import retire_native_parent
                if primary_failure is not None and owned_phases:
                    from owned_original_model_exchange import retire_launcher_requests
                    retire_launcher_requests(args.exchange, args.run_id, owned_phases,
                        max_calls=args.max_calls, deadline=graph_retirement_deadline, cancel_only=True)
                native_retirement = retire_native_parent(process, native_identity, deadline=graph_retirement_deadline)
                if primary_failure is not None and owned_phases:
                    retire_launcher_requests(args.exchange, args.run_id, owned_phases,
                        max_calls=args.max_calls, deadline=graph_retirement_deadline)
                atomic_json(Path(args.exchange) / (
                    'abnormal-native-parent-retirement.json' if primary_failure is not None
                    else 'completed-native-parent-retirement.json'), dict(
                    primary_failure_type=type(primary_failure).__name__ if primary_failure is not None else None,
                    **native_retirement))
            settle_tool_graph(worker, broker, publication,
                deadline=graph_retirement_deadline,
                primary_failure=primary_failure)
        except BaseException as cleanup_error:
            # Retire every separately known TOOL owner even when the native
            # parent remains unproven; preserve publication files in that case.
            secondary = None
            try:
                settle_tool_graph(worker, broker, publication,
                    deadline=graph_retirement_deadline, allow_publication_retirement=False)
            except BaseException as tool_cleanup_error:
                secondary = tool_cleanup_error
            atomic_json(Path(args.exchange) / 'protected-retained-owner.json', dict(
                run_id=args.run_id, transport=TRANSPORT,
                primary_failure_type=type(primary_failure).__name__ if primary_failure else None,
                cleanup_failure_type=type(cleanup_error).__name__,
                terminal_published=False, tool_worker_retirement_unproven=True,
                publication_path=str(publication.root) if publication else None,
                secondary_tool_cleanup_type=type(secondary).__name__ if secondary else None))
            errors = [e for e in (primary_failure, cleanup_error, secondary) if e is not None]
            if len(errors) > 1:
                raise BaseExceptionGroup('primary_and_retained_owner_failures', errors) from primary_failure
            raise
        if broker:
            atomic_json(Path(args.exchange) / 'tool-worker-receipt.json', dict(
                version=1, failure=broker.failure, calls=broker.worker.receipts,
                filesystem_refusal_receipts=broker.filesystem_refusal_receipts,
                concurrency='serialized_transport_original_tool_bodies',
                isolation='separate_namespace_no_model_control_mounts'))
        if owned_phases:
            ready=Path(args.exchange)/'native-terminal-ready.json'
            if pending_terminal is None and ready.exists():
                from owned_original_model_exchange import _read_snapshot
                pending_terminal,_=_read_snapshot(ready,1048576)
                if (pending_terminal.get('run_id')!=args.run_id or
                        pending_terminal.get('operation')!='terminal' or
                        pending_terminal.get('payload',{}).get('owned_reasoner_retired') is not True):
                    raise ValueError('Owned original native terminal identity')
            if pending_terminal is not None:
                pending_terminal['payload']['tool_worker_calls_dispatched']=broker.worker.sequence if broker is not None else 0
                pending_terminal['payload']['tool_worker_completed_calls']=len(broker.worker.receipts) if broker is not None else 0
                pending_terminal['payload']['tool_worker_reaped']=broker is not None and broker.worker.process.poll() is not None
                pending_terminal['payload']['tool_broker_thread_retired']=broker is not None and not broker.thread.is_alive()
                from original_failed_evidence import promote
                try:
                    partial_sha = promote(args.exchange, args.run_id, pending_terminal)
                except (OSError, TypeError, ValueError) as partial_error:
                    # Primary failed outcome remains; invalid capture grants no partial credit.
                    pending_terminal['payload']['partial_evidence_error_type'] = type(partial_error).__name__
                else:
                    if partial_sha is not None:
                        pending_terminal['payload']['failed_native_partial_staging_sha256'] = partial_sha
                atomic_json(Path(args.exchange)/'terminal.json',pending_terminal)


if __name__ == '__main__':
    raise SystemExit(main())
