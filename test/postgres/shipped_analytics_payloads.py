# SPDX-License-Identifier: MIT
"""PG16 replay of historical wire shapes and forward-compatible field projection.

The tracked fixture pins source hashes/line evidence, fixed vocabularies and
synthetic preference values. It contains no captured user data. No pinned build
has a first_token call-site emitter; master registers its vocabulary. The
production replay independently proves the four other snapshot emitters were
refused by #1201.
"""
import argparse
import contextlib
import io
import itertools
import json
import os
import shutil
from pathlib import Path
import sys
import tempfile
from time import perf_counter

from postgres_migration_fixture import PostgresMigrationFixture

ROOT = Path(__file__).resolve().parents[2]
FIX = '20261116150312_shipped_log_payloads_failure_alert_registry.sql'
BUILDS = json.loads((Path(__file__).parent / 'fixtures/shipped_analytics_payloads.json').read_text())
BATCH_SIZE = 25


def run_batches(fixture, statements, *, label, setup='', rollback=False):
    """Bound each psql call, including its transaction and optional setup.

    Production probes roll back each batch; shipped inserts commit each batch.
    Setup is repeated because fixture.run opens a fresh database connection.
    """
    rows = []
    durations = []
    for start in range(0, len(statements), BATCH_SIZE):
        batch = statements[start:start + BATCH_SIZE]
        sql = '\n'.join(['BEGIN;', setup, *batch,
                         'ROLLBACK;' if rollback else 'COMMIT;'])
        started = perf_counter()
        output, _ = fixture.run(sql)
        durations.append(perf_counter() - started)
        batch_rows = output.splitlines()
        assert len(batch_rows) == len(batch), (label, start, len(batch_rows))
        rows.extend(batch_rows)
    print(f'BATCH {label}: size<={BATCH_SIZE} batches={len(durations)} '
          f'slowest={max(durations, default=0):.3f}s')
    return rows


def literal(value):
    return 'NULL' if value is None else "'" + str(value).replace("'", "''") + "'"


def log_sql(event, fields, device):
    return (f"SELECT public.record_app_log_v2({literal(event)},'info',"
            f"p_fields=>{literal(json.dumps(fields))}::jsonb,"
            f"p_device_id=>{literal(device)});")


def replay(fixture):
    for build in BUILDS:
        device = build['commit']
        for truth in ('false', 'true'):
            fields = {k: (truth if v == 'false' else v) for k, v in build['snapshot'].items()}
            for trail in (True, False):
                wire = fields.copy()
                if not trail:
                    wire.pop('trail')
                assert fixture.run(log_sql('settings.snapshot.observed', wire, device))[0] == 'recorded'
        print(f"REPLAY {device} {build['version']} snapshot accepted (string flags, with/without trail)")
        for milestone in build['milestones']:
            extra = literal(json.dumps(milestone['extra'])) if milestone['extra'] is not None else 'NULL'
            fixture.run(f"SELECT public.record_user_milestone({literal(device)},{literal(milestone['name'])},"
                        f"p_app_version=>{literal(build['version'].split('+')[0])},p_platform=>'android',"
                        f"p_os_version=>'Android 16',p_extra_data=>{extra});")
            stored = fixture.run(f"SELECT extra_data::text FROM public.user_milestones WHERE device_id={literal(device)} AND milestone={literal(milestone['name'])};")[0]
            assert (json.loads(stored) if stored else None) == milestone['extra']
        for feature in build['features']:
            fixture.run(f"SELECT public.upsert_feature_usage({literal(device)},{literal(feature)},p_increment=>1);")
        assert fixture.run(f"SELECT count(*) FROM public.feature_usage WHERE device_id={literal(device)};")[0] == str(len(build['features']))
        print(f"REPLAY {device} milestones={len(build['milestones'])} features={len(build['features'])} accepted")
        if build['first_token']:
            # Every wire bucket and fixed route/provider, as passed through
            # LogValue.token's explicit bucket exceptions in this commit.
            statements = []
            for index, (route, provider, latency, prompt, tools) in enumerate(itertools.product(
                    ('plain', 'agent'), ('free', 'openrouter', 'openai', 'google', 'chatgpt', 'self_hosted'),
                    ('<1s', '1-2s', '2-4s', '4-8s', '>8s'), ('<1k', '1-4k', '4-16k', '>16k'), ('0', '1', '2+'))):
                fields = dict(route=route, provider=provider, firstTokenMs=latency, promptTokens=prompt, toolCalls=tools,
                              trail='chat.turn.first_token.0')
                statements.append(log_sql('chat.turn.first_token', fields, f'{device}-{index}'))
            results = run_batches(fixture, statements, label=f'{device} first_token')
            assert results == ['recorded'] * len(statements)
            print(f'REPLAY {device} first_token: all 720 fixed combinations accepted')


def compatibility(fixture):
    cases = [
        ('settings.snapshot.observed', {'syncEnabled': 'true', 'futureField': 'synthetic'}, {'syncEnabled': 'true'}),
        ('settings.snapshot.observed', {'sshTargetsConfigured': 1, 'tasksOpen': {'private': 'SYNTHETIC_PRIVATE'}}, {}),
        ('settings.snapshot.observed', {'themeMode': [], 'trail': {'private': 'SYNTHETIC_PRIVATE'}}, {}),
        ('chat.turn.first_token', {'route': 'agent', 'provider': 'future', 'firstTokenMs': '<1s', 'promptTokens': 1, 'toolCalls': True, 'futureField': 'SYNTHETIC_PRIVATE'}, {'route': 'agent', 'firstTokenMs': '<1s'}),
        ('chat.turn.first_token', {'route': ['SYNTHETIC_PRIVATE'], 'trail': 'invalid private text'}, {}),
        ('chat.turn.first_token', {}, {}),
        ('settings.snapshot.observed', {**BUILDS[-1]['snapshot'], **{f'future{i}': {'private': 'SYNTHETIC_PRIVATE'} for i in range(10)}}, BUILDS[-1]['snapshot']),
    ]
    failures = []
    for i, (event, fields, expected) in enumerate(cases):
        device = f'compatibility-{i}'
        try:
            assert fixture.run(log_sql(event, fields, device))[0] == 'recorded'
            stored = fixture.run(f"SELECT fields::text FROM public.app_logs WHERE device_id='{device}';")[0]
            assert json.loads(stored) == expected, (stored, expected)
        except AssertionError as error:
            failures.append(str(error))
    if failures:
        for failure in failures:
            print('RED compatibility:', failure)
        raise AssertionError(f'{len(failures)} compatibility cases rejected (synthetic, NOT shipped payloads)')
    # Preserve the envelope, size and ordinary-event restrictions.
    for sql in [
        log_sql('chat.other.observed', {'nested': {}}, 'bad'),
        log_sql('settings.snapshot.observed', {'future': 'x' * 2050}, 'bad'),
        "SELECT public.record_app_log_v2('settings.snapshot.observed','info',p_fields=>'[]',p_device_id=>'bad');",
        "SELECT public.record_app_log_v2('settings.snapshot.observed','info',p_device_id=>'');",
    ]:
        _, error = fixture.run(sql, 3)
        assert '22023' in error
    print('PASS compatibility: union fields preserved; unknown/invalid fields filtered; envelope guards preserved')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--production', action='store_true', help='A/B/C aggregate shape and value replay only')
    args = parser.parse_args()
    pg_bin = os.environ.get('UNBOUND_PG_BIN', str(Path.home() / '.local/opt/pgsql16/bin'))
    (ROOT / 'build').mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='shipped-payloads-pg.', dir=ROOT / 'build') as directory:
        descriptor = os.open(directory, os.O_RDONLY)
        previous = tempfile.tempdir
        try:
            tempfile.tempdir = f'/proc/{os.getpid()}/fd/{descriptor}'
            with contextlib.redirect_stdout(io.StringIO()):
                fixture = PostgresMigrationFixture(pg_bin, os.environ.get('UNBOUND_PSQL') or shutil.which('psql'),
                                                   exclude_migrations=[])
                fixture.__enter__()
            try:
                if args.production:
                    from production_analytics_shapes import replay_production
                    replay_production(fixture)
                else:
                    replay(fixture)
                    compatibility(fixture)
                if not args.production:
                    signature = 'public.record_app_log_v2(text,text,text,jsonb,text,text,text,text,text,uuid,text)'
                    fixed = fixture.run(f"SELECT pg_get_functiondef('{signature}'::regprocedure);")[0]
                    fixture.run((ROOT / 'supabase/rollbacks' / FIX.replace('.sql', '.rollback.sql')).read_text())
                    _, error = fixture.run(log_sql('settings.snapshot.observed', {'futureField': 'token'}, 'rollback'), 3)
                    assert '22023' in error
                    fixture.run((ROOT / 'supabase/migrations' / FIX).read_text())
                    assert fixture.run(f"SELECT pg_get_functiondef('{signature}'::regprocedure);")[0] == fixed
                    print('PASS fix rollback/reapply')
            finally:
                fixture.close()
        finally:
            tempfile.tempdir = previous
            os.close(descriptor)
    return 0


if __name__ == '__main__':
    sys.exit(main())
