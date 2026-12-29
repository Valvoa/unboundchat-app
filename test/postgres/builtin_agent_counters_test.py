# SPDX-License-Identifier: MIT
"""PG16 proofs for fixed product counters, metadata, and old-server refusal."""
import argparse
import contextlib
import io
import os
from pathlib import Path
import shutil
import sys
import tempfile

from postgres_migration_fixture import PostgresMigrationFixture
from shipped_analytics_payloads import replay, compatibility
from production_analytics_shapes import replay_production

ROOT = Path(__file__).resolve().parents[2]
MIGRATION = '20261116150311_builtin_agent_counters_failure_alert_registry.sql'
FIX = '20261116150312_shipped_log_payloads_failure_alert_registry.sql'
FIX_ROLLBACK = FIX.removesuffix('.sql') + '.rollback.sql'
ROLLBACK = MIGRATION.removesuffix('.sql') + '.rollback.sql'
FAMILIES = 'web browser files documents media code ssh google mcp memory skills tasks schedule delegate core'.split()
FEATURES = [f'tool_{family}_{origin}' for family in FAMILIES for origin in ('auto', 'asked')] + [
    f'chat_turn_{route}' for route in ('plain', 'agent', 'hermes', 'image')] + [
    'run_inbox_opened', 'browser_takeover_opened', 'assistant_memory_opened',
    'assistant_skills_opened', 'agent_settings_opened', 'tasks_opened', 'ssh_targets_opened']


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--pg-bin', default=os.environ.get(
        'UNBOUND_PG_BIN', str(Path.home() / '.local/opt/pgsql16/bin')))
    parser.add_argument('--psql', default=os.environ.get('UNBOUND_PSQL') or shutil.which('psql'))
    args = parser.parse_args()
    assert args.psql, 'PG16 psql required'
    (ROOT / 'build').mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='agent-counters-pg.', dir=ROOT / 'build') as directory:
        descriptor = os.open(directory, os.O_RDONLY)
        previous = tempfile.tempdir
        try:
            tempfile.tempdir = f'/proc/{os.getpid()}/fd/{descriptor}'
            with contextlib.redirect_stdout(io.StringIO()):
                # Rollbacks restore this pair's historical baseline, not later snapshots.
                excluded = [MIGRATION, FIX] + [
                    path.name for path in (ROOT / 'supabase/migrations').glob('*.sql')
                    if path.name > FIX]
                fixture = PostgresMigrationFixture(args.pg_bin, args.psql,
                                                   exclude_migrations=excluded)
                fixture.__enter__()
            try:
                signatures = [
                    'public.upsert_feature_usage(text,text,date,integer)',
                    'public.record_user_milestone(text,text,text,text,text,text,jsonb)',
                    'public.record_app_log_v2(text,text,text,jsonb,text,text,text,text,text,uuid,text)',
                ]
                def metadata(signature):
                    return fixture.run(f"SELECT json_build_array(proacl,prosecdef,proconfig,pg_get_function_identity_arguments(oid),pg_get_function_result(oid)) FROM pg_proc WHERE oid='{signature}'::regprocedure;")[0]
                before = [metadata(signature) for signature in signatures]
                def definitions():
                    return [fixture.run(f"SELECT pg_get_functiondef('{signature}'::regprocedure);")[0]
                            for signature in signatures]
                def registry():
                    return fixture.run("SELECT kind,token FROM public.failure_registry ORDER BY kind,token;")[0]
                before_definitions = definitions()
                before_registry = registry()
                for feature in FEATURES:
                    _, error = fixture.run(f"SELECT public.upsert_feature_usage('old-server','{feature}');", 3)
                    assert '22023' in error
                print('RED old-server control: rejected all 41 new fixed feature names (22023)')
                fixture.run((ROOT / 'supabase/migrations' / MIGRATION).read_text())
                original_definitions = definitions()
                fixture.run((ROOT / 'supabase/migrations' / FIX).read_text())
                assert definitions()[:2] == original_definitions[:2]
                assert [metadata(signature) for signature in signatures] == before
                for role in ('anon', 'authenticated', 'service_role'):
                    for feature in FEATURES:
                        fixture.run(f"SET ROLE {role}; SELECT public.upsert_feature_usage('counter-{role}','{feature}');")
                    for milestone, key, values in [
                        ('onboarding_choice', 'choice', ['chat', 'connect', 'cloud', 'api_key', 'skip']),
                        ('hermes_pair_started', 'mechanism', ['manual_hosted', 'invite', 'byoc', 'simple', 'add_code']),
                        ('hermes_paired', 'mechanism', ['manual_hosted', 'invite', 'byoc', 'simple', 'add_code']),
                    ]:
                        for value in values:
                            fixture.run(f"SET ROLE {role}; SELECT public.record_user_milestone('counter-{role}-{value}','{milestone}',p_extra_data=>'{{\"{key}\":\"{value}\"}}');")
                        for extra in ['{}', '{"content":"SYNTHETIC_PRIVATE"}', f'{{"{key}":null}}', f'{{"{key}":"unknown"}}', f'{{"{key}":"{values[0]}","content":"SYNTHETIC_PRIVATE"}}', '[]', f'{{"{key}":1}}']:
                            _, error = fixture.run(f"SET ROLE {role}; SELECT public.record_user_milestone('invalid','{milestone}',p_extra_data=>'{extra}');", 3)
                            assert '22023' in error
                    _, error = fixture.run(f"SET ROLE {role}; SELECT public.upsert_feature_usage('invalid','SYNTHETIC_PRIVATE');", 3)
                    assert '22023' in error
                valid_timing = '{"route":"agent","provider":"openrouter","firstTokenMs":"<1s","promptTokens":">16k","toolCalls":"2+"}'
                assert fixture.run(f"SELECT public.record_app_log_v2('chat.turn.first_token','info',p_fields=>'{valid_timing}',p_device_id=>'timing');")[0] == 'recorded'
                snapshot_keys = ['sshTargetsConfigured', 'googleConnectorLinked', 'mcpServersConfigured', 'schedulesActive', 'userSkillsPresent', 'memoryNotesPresent', 'browserSignedInSites', 'tasksOpen', 'projectsPresent', 'syncEnabled', 'appLockEnabled', 'appLockMode', 'lockOnBackground', 'analyticsEnabled', 'backupConfigured', 'scheduledBackupEnabled', 'agentNotificationsEnabled', 'agentSemanticMemoryEnabled', 'themeMode', 'dynamicColorEnabled', 'plan']
                import json
                snapshot = json.dumps(dict.fromkeys(snapshot_keys, 'true'))
                assert fixture.run(f"SELECT public.record_app_log_v2('settings.snapshot.observed','info',p_fields=>'{snapshot}',p_device_id=>'snapshot');")[0] == 'recorded'
                _, error = fixture.run(f"SELECT public.record_app_log_v2('chat.other.observed','info',p_fields=>'{valid_timing}',p_device_id=>'invalid');", 3)
                assert '22023' in error
                for event, fields in [('chat.turn.first_token', valid_timing[:-1] + ',"content":"SYNTHETIC_PRIVATE"}'), ('settings.snapshot.observed', snapshot[:-1] + ',"content":"SYNTHETIC_PRIVATE"}')]:
                    assert fixture.run(f"SELECT public.record_app_log_v2('{event}','info',p_fields=>'{fields}',p_device_id=>'projected');")[0] == 'recorded'
                assert fixture.run("SELECT count(*) FROM public.app_logs WHERE fields::text LIKE '%SYNTHETIC_PRIVATE%';")[0] == '0'
                assert fixture.run("SELECT count(*) FROM public.feature_usage WHERE device_id LIKE 'counter-%';")[0] == '123'
                # The readout query of our dashboard is not part of this copy.

                assert definitions() != before_definitions
                assert registry() != before_registry
                fixture.run((ROOT / 'supabase/rollbacks' / FIX_ROLLBACK).read_text())
                assert definitions() == original_definitions
                fixture.run((ROOT / 'supabase/rollbacks' / ROLLBACK).read_text())
                assert definitions() == before_definitions
                assert [metadata(signature) for signature in signatures] == before
                assert registry() == before_registry
                assert fixture.run("SELECT count(*) FROM public.feature_usage WHERE device_id LIKE 'counter-%';")[0] == '123'
                print('Rollback: PASS (3 exact master function definitions, security/grants, registry; collected counters retained)')
                # A rollback must leave the forward migration safe to apply again.
                fixture.run((ROOT / 'supabase/migrations' / MIGRATION).read_text())
                fixture.run((ROOT / 'supabase/migrations' / FIX).read_text())
                assert fixture.run(f"SELECT public.record_app_log_v2('chat.turn.first_token','info',p_fields=>'{valid_timing}',p_device_id=>'reapply');")[0] == 'recorded'
                # Keep historical wire replays in the existing CI inventory.
                replay(fixture)
                compatibility(fixture)
                replay_production(fixture)
            finally:
                fixture.close()
        finally:
            tempfile.tempdir = previous
            os.close(descriptor)
    print('Builtin agent counters: PASS (41 features; 5 choices; 5 pairing mechanisms; dropped unknown content; preserved security/grants)')
    return 0


if __name__ == '__main__':
    sys.exit(main())
