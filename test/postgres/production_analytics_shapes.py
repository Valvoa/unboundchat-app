# SPDX-License-Identifier: MIT
"""Bounded A/B/C replay of content-free production shapes and value variants.

The fixture has only event/name, JSON type and fixed vocabulary data. Values
are synthetic unless an observed vocabulary value exists for that event/key.
Each case uses the same fake device/session; per-batch rollback isolates
probes and versions, and deleting that device's rows makes assertions independent
of deduplication, admission quotas and milestone COALESCE behavior.
"""
import copy
import json
from pathlib import Path

from shipped_analytics_payloads import BUILDS, FIX, ROOT, literal, run_batches

MIGRATION = '20261116150311_builtin_agent_counters_failure_alert_registry.sql'
DATA = json.loads((Path(__file__).parent / 'fixtures/production_analytics_shapes.json').read_text())
FLAGS = ('sshTargetsConfigured googleConnectorLinked mcpServersConfigured '
         'schedulesActive userSkillsPresent memoryNotesPresent browserSignedInSites '
         'tasksOpen projectsPresent').split()


def fields_for(shape, vocabulary, name_key, value_key, type_key):
    if shape[type_key] is None:
        return None
    assert shape[type_key] == 'object', shape
    values = {'string': 'synthetic', 'number': 1, 'boolean': True,
              'null': None, 'array': [], 'object': {}}
    fields = {}
    snapshot_values = dict(BUILDS[-1]['snapshot'], autonomy='default',
                           conversationId='lt100', entityKind='new_chat',
                           privateChat='false', phase='loaded', runId='1',
                           backgroundLearningEnabled='false', curatorLlmPassEnabled='false',
                           memoryEnabled='false', userProfileEnabled='false',
                           lockDelaySeconds='0', mode='disabled', operation='load')
    for pair in (shape['keyset'] or '').split(','):
        if not pair:
            continue
        key, kind = pair.split(':')
        observed = [v[value_key] for v in vocabulary
                    if v[name_key] == shape[name_key] and v['k'] == key]
        # Aggregates contain types, not private values. Use emitter-valid
        # synthetic representatives for the five snapshot shapes instead of
        # arbitrary "synthetic" strings that no emitter could send.
        fallback = (snapshot_values[key] if shape.get('event') == 'settings.snapshot.observed'
                    else copy.deepcopy(values[kind]))
        fields[key] = observed[0] if observed else fallback
    return fields


def cases():
    result = []
    def add(group, rpc, name, fields=None, **extra):
        result.append(dict(group=group, rpc=rpc, name=name, fields=fields, **extra))
    for shape in DATA['app_logs_shapes']:
        fields = fields_for(shape, DATA['app_logs_vocab_values'], 'event', 'v', 'fields_type')
        name = f"{shape['event']} [{shape['lvl']}; {shape['keyset']}]"
        add('app log shapes', 'log', name, fields, event=shape['event'], level=shape['lvl'])
        # Every observed value on every applicable shape, rather than trusting
        # a single arbitrary representative for each key set.
        for vocab in DATA['app_logs_vocab_values']:
            if vocab['event'] == shape['event'] and fields is not None and vocab['k'] in fields:
                variant = dict(fields, **{vocab['k']: vocab['v']})
                add('app log vocabulary', 'log', f"{name} {vocab['k']}={vocab['v']}",
                    variant, event=shape['event'], level=shape['lvl'])
    for shape in DATA['milestone_shapes']:
        fields = fields_for(shape, DATA['milestone_extra_values'], 'milestone', 'val', 'extra_type')
        name = f"{shape['milestone']} [{shape['platform']}; {shape['keyset']}]"
        add('milestone shapes', 'milestone', name, fields,
            milestone=shape['milestone'], platform=shape['platform'])
        for vocab in DATA['milestone_extra_values']:
            if vocab['milestone'] == shape['milestone'] and fields is not None and vocab['k'] in fields:
                add('milestone vocabulary', 'milestone', f"{name} {vocab['k']}={vocab['val']}",
                    dict(fields, **{vocab['k']: vocab['val']}),
                    milestone=shape['milestone'], platform=shape['platform'])
    for feature in DATA['feature_names']:
        add('feature names', 'feature', feature['feature_name'], feature=feature['feature_name'])
    full = BUILDS[-1]['snapshot']
    assert len(full) == 22
    add('full snapshot', 'log', 'master 22-field snapshot', full,
        event='settings.snapshot.observed', level='info')
    for flag in FLAGS:
        for value in (True, False, 'true', 'false'):
            for group, base in [('legacy flag values', {}), ('full snapshot flag values', full)]:
                add(group, 'log', f'{flag}={json.dumps(value)}', dict(base, **{flag: value}),
                    event='settings.snapshot.observed', level='info')
    for flag in FLAGS:
        for value in (1, 'future'):
            add('legacy flag other scalars', 'log', f'{flag}={json.dumps(value)}', {flag: value},
                event='settings.snapshot.observed', level='info', expected={})
            add('extension flag filtering', 'log', f'{flag}={json.dumps(value)}',
                dict(full, **{flag: value}), event='settings.snapshot.observed', level='info',
                expected={k: v for k, v in full.items() if k != flag})
    # A-valid boundary witnesses: unknown fields, wrong semantic flag types,
    # model/trail special syntax and JSON scalars.
    for event in ('settings.snapshot.observed', 'chat.turn.first_token', 'chat.other.observed'):
        for fields in (None, {}, {'futureKey': 'diagnostic', 'sshTargetsConfigured': 1},
                       {'futureFlag': True, 'model': '~model/path:tag', 'trail': 'x' * 1024},
                       {f'key{i}': i for i in range(16)},
                       {'firstTokenMs': 'slow', 'promptTokens': 5, 'unknown': False}):
            add('legacy boundary values', 'log', f'{event} {json.dumps(fields)}', fields,
                event=event, level='info')
    return result


# Catch only validation refusals: all other SQL errors fail the test. The
# wrapper verifies a real insert, not just an RPC invocation with no error.
REPLAY_FUNCTION = """
CREATE FUNCTION pg_temp.replay_shape(c jsonb) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE stored jsonb; verdict text; field_input jsonb;
BEGIN
  DELETE FROM public.app_logs WHERE device_id = 'production-shape-replay';
  DELETE FROM public.user_milestones WHERE device_id = 'production-shape-replay';
  DELETE FROM public.feature_usage WHERE device_id = 'production-shape-replay';
  DELETE FROM public.telemetry_ingest_counters;
  field_input := NULLIF(c->'fields', 'null'::jsonb);
  IF c->>'rpc' = 'log' THEN
    verdict := public.record_app_log_v2(c->>'event', c->>'level',
      p_fields=>field_input, p_device_id=>'production-shape-replay',
      p_session_id=>'syntheticsession');
    IF verdict <> 'recorded' THEN RAISE EXCEPTION 'Unexpected verdict %', verdict; END IF;
    SELECT fields INTO STRICT stored FROM public.app_logs
      WHERE device_id = 'production-shape-replay';
  ELSIF c->>'rpc' = 'milestone' THEN
    PERFORM public.record_user_milestone('production-shape-replay', c->>'milestone',
      p_platform=>c->>'platform', p_extra_data=>field_input);
    SELECT extra_data INTO STRICT stored FROM public.user_milestones
      WHERE device_id = 'production-shape-replay';
  ELSE
    PERFORM public.upsert_feature_usage('production-shape-replay', c->>'feature');
    SELECT to_jsonb(usage_count) INTO STRICT stored FROM public.feature_usage
      WHERE device_id = 'production-shape-replay';
  END IF;
  RETURN jsonb_build_object('accepted', true, 'stored', stored);
EXCEPTION WHEN SQLSTATE '22023' THEN
  RETURN jsonb_build_object('accepted', false, 'error', SQLERRM);
END;
$$;
"""


def run_version(fixture, inputs, version):
    statements = [f'SELECT pg_temp.replay_shape({literal(json.dumps(c))}::jsonb);' for c in inputs]
    # Every batch recreates its connection-local function and rolls back all
    # probe mutations. Only the explicit A/B/C migration steps persist.
    output = run_batches(fixture, statements, label=f'production {version}',
                         setup=REPLAY_FUNCTION, rollback=True)
    rows = [json.loads(line) for line in output]
    assert len(rows) == len(inputs)
    return rows


def replay_production(fixture):
    """Called by the existing gate-inventoried counters test, starting at C."""
    assert len(DATA['app_logs_shapes']) == 701
    assert len(DATA['milestone_shapes']) == 18
    assert len(DATA['feature_names']) == 9
    inputs = cases()
    fix_sql = (ROOT / 'supabase/migrations' / FIX).read_text()
    base_sql = (ROOT / 'supabase/migrations' / MIGRATION).read_text()
    # Explicit rollback definitions are A, not an inferred older migration.
    fixture.run((ROOT / 'supabase/rollbacks' / FIX.replace('.sql', '.rollback.sql')).read_text())
    fixture.run((ROOT / 'supabase/rollbacks' / MIGRATION.replace('.sql', '.rollback.sql')).read_text())
    results = {'A': run_version(fixture, inputs, 'A')}
    production_groups = ('app log shapes', 'app log vocabulary', 'milestone shapes',
                         'milestone vocabulary', 'feature names')
    for i, case in enumerate(inputs):
        if case['group'] in production_groups and case.get('event', 'present') is not None:
            assert results['A'][i]['accepted'], (case, results['A'][i])
    fixture.run(base_sql)
    results['B'] = run_version(fixture, inputs, 'B')
    fixture.run(fix_sql)
    results['C'] = run_version(fixture, inputs, 'C')
    differences = []
    for i, case in enumerate(inputs):
        a, c = results['A'][i], results['C'][i]
        if a['accepted']:
            assert c['accepted'], (case, a, c)
        elif case.get('event') is not None:
            assert c['accepted'], (case, c)
        else:
            assert a == results['B'][i] == c, (case, a, c)
        # Python treats True == 1; canonical JSON preserves that type distinction.
        if case['group'] in production_groups and a['accepted'] and (json.dumps(a['stored'], sort_keys=True)
                              != json.dumps(c['stored'], sort_keys=True)):
            differences.append(case['name'])
        if 'expected' in case:
            assert c['stored'] == case['expected'], (case, c)
        if case['group'] in ('full snapshot', 'full snapshot flag values'):
            assert c['stored'] == case['fields'], (case, c)
    assert not differences, differences
    for group in dict.fromkeys(c['group'] for c in inputs):
        indices = [i for i, c in enumerate(inputs) if c['group'] == group]
        counts = ' '.join(f"{v}={sum(results[v][i]['accepted'] for i in indices)}/{sum(not results[v][i]['accepted'] for i in indices)}"
                          for v in ('A', 'B', 'C'))
        print(f'PRODUCTION {group}: total={len(indices)} accepted/refused {counts}')
    for version in ('B', 'C'):
        refused = [inputs[i] for i, row in enumerate(results[version])
                   if not row['accepted'] and inputs[i]['group'] == 'app log shapes']
        if version == 'B':
            regressions = [inputs[i] for i, row in enumerate(results['B'])
                           if not row['accepted'] and results['A'][i]['accepted']
                           and inputs[i]['group'] == 'app log shapes']
            assert len(regressions) == 4, regressions
            assert all(c['event'] == 'settings.snapshot.observed' for c in regressions)
        for case in refused:
            print(f'RED {version} shape refusal: {case["name"]}')
    for version in ('B', 'C'):
        for i, case in enumerate(inputs):
            if not results[version][i]['accepted'] and case['group'] != 'app log shapes':
                print(f'RED {version} {case["group"]}: {case["name"][:250]}')
    print('PASS A/C production stored fields and milestone extras: no differences')
    privacy_probes(fixture)
    field_rule_probes(fixture)


def privacy_probes(fixture):
    """Compare tracked production A, strict B and projected C definitions."""
    inputs = []
    expected = []
    production_expected = []
    for event, union_key in [('settings.snapshot.observed', 'autonomy'),
                             ('chat.turn.first_token', 'provider')]:
        probes = [
            ('deputy credential', {'content': 'sk-proj-SYNTHETIC'}, {}, True),
            ('credential', {'content': 'sk-proj-SYNTHETIC_PRIVATE'}, {}, True),
            ('free text key', {'freeText': 'SYNTHETIC_PRIVATE'}, {}, True),
            ('email', {union_key: 'synthetic@example.invalid'}, {}, False),
            ('overlong token (65 chars)', {union_key: 'x' * 65}, {}, True),
            ('invalid mixed emitter', {'syncEnabled': 'true', 'runId': 'sk-proj-SYNTHETIC_PRIVATE'},
             {'syncEnabled': 'true'} if event.startswith('settings.') else {}, True),
            ('valid mixed emitter', {'syncEnabled': 'true', 'runId': '1'},
             {'syncEnabled': 'true', 'runId': '1'} if event.startswith('settings.') else {}, True),
        ]
        for name, fields, wanted, verbatim in probes:
            inputs.append(dict(rpc='log', event=event, level='info', fields=fields, name=name))
            expected.append(wanted)
            production_expected.append(fields if verbatim else None)
    fixed = (ROOT / 'supabase/migrations' / FIX).read_text()
    try:
        fixture.run((ROOT / 'supabase/rollbacks' / FIX.replace('.sql', '.rollback.sql')).read_text())
        fixture.run((ROOT / 'supabase/rollbacks' / MIGRATION.replace('.sql', '.rollback.sql')).read_text())
        production = run_version(fixture, inputs, 'A privacy')
        fixture.run((ROOT / 'supabase/migrations' / MIGRATION).read_text())
        strict = run_version(fixture, inputs, 'B privacy')
    finally:
        fixture.run(fixed)
    projected = run_version(fixture, inputs, 'C privacy')
    for case, a, b, c, original, fields in zip(
            inputs, production, strict, projected, production_expected, expected):
        if original is None:
            assert not a['accepted'], (case, a)
        else:
            assert a == dict(accepted=True, stored=original), (case, a)
        # replay_shape catches only 22023; any other SQL failure is fatal.
        assert not b['accepted'], (case, b)
        assert c == dict(accepted=True, stored=fields), (case, c)
        a_result = json.dumps(a['stored']) if a['accepted'] else 'refused (22023)'
        print(f"PRIVACY {case['event']} {case['name']}: input={json.dumps(case['fields'])} "
              f"A={a_result} B=refused (22023) C={json.dumps(c['stored'])}")


def field_rule_probes(fixture):
    flags = [k for k, v in BUILDS[-1]['snapshot'].items() if v in ('true', 'false')]
    flags += ['memoryEnabled', 'userProfileEnabled', 'backgroundLearningEnabled',
              'curatorLlmPassEnabled', 'privateChat']
    vocabulary = {
        'appLockMode': ['disabled', 'pin', 'biometric'],
        'mode': ['disabled', 'pin', 'biometric'],
        'themeMode': ['light', 'dark', 'system'],
        'plan': ['free', 'trial', 'pro', 'unknown'],
        'operation': ['load', 'lock_on_background', 'lock_delay'],
        'entityKind': ['agent_runtime', 'agent_admission', 'new_chat'],
        'phase': ['loaded', 'load_failed', 'updated'],
        'autonomy': ['default', 'ask_every_time', 'semi_autonomous', 'fully_autonomous'],
        'conversationId': ['unset', 'set', 'lt100', 'lt10k', 'ge10k'],
        'runId': ['0', '1', '9223372036854775807'],
        'lockDelaySeconds': ['0', '1', '9223372036854775807'],
        'trail': ['settings.snapshot.observed.0', 'x' * 1024],
    }
    timing = dict(route=['plain', 'agent'],
                  provider=['free', 'openrouter', 'openai', 'google', 'chatgpt', 'self_hosted'],
                  firstTokenMs=['<1s', '1-2s', '2-4s', '4-8s', '>8s'],
                  promptTokens=['<1k', '1-4k', '4-16k', '>16k'], toolCalls=['0', '1', '2+'],
                  trail=['chat.turn.first_token.0', 'x' * 1024])
    inputs = []
    expected = []
    for event, rules in [('settings.snapshot.observed', dict(vocabulary, **{
            k: [True, False, 'true', 'false'] for k in flags})),
                         ('chat.turn.first_token', timing)]:
        for key, values in rules.items():
            for value in values:
                inputs.append(dict(rpc='log', event=event, level='info', fields={key: value}))
                expected.append({key: value})
            for value in [None, [], {}, 1, -1, 1.5, 'synthetic@example.invalid',
                          ('invalid trail text' if key == 'trail' else 'sk-proj-SYNTHETIC_PRIVATE'),
                          'x' * (1025 if key == 'trail' else 81)]:
                inputs.append(dict(rpc='log', event=event, level='info', fields={key: value}))
                expected.append({})
        # A union permits valid fields from independent emitters together.
        if event.startswith('settings.'):
            fields = {k: v[0] for k, v in rules.items()}
            inputs.append(dict(rpc='log', event=event, level='info', fields=fields))
            expected.append(fields)
    for case, actual, wanted in zip(inputs, run_version(fixture, inputs, 'field rules'), expected):
        assert actual == dict(accepted=True, stored=wanted), (case, actual, wanted)
    print(f'PASS field rules: {len(inputs)} valid vocabulary, invalid type/value and union cases')
