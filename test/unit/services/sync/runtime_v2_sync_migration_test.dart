// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final sql = File(
    'supabase/migrations/20260928010000_agent_runtime_v2_sync.sql',
  ).readAsStringSync();

  test('new sync tables match production read and write gates', () {
    expect(sql, contains("SET LOCAL lock_timeout = '5s'"));
    final policies = sql.substring(
      sql.indexOf("'CREATE POLICY %I ON public.%I FOR SELECT"),
      sql.indexOf("entity || '_delete', entity);") +
          "entity || '_delete', entity);".length,
    );
    final select = policies.substring(
      0,
      policies.indexOf("entity || '_select', entity);"),
    );
    expect(select, contains('is_sync_read_format_compatible'));
    expect(select, isNot(contains('is_current_sync_session_generation')));
    expect(policies, contains('is_sync_profile_active'));
    expect(policies, contains('is_current_sync_session_generation'));
    expect(policies, isNot(contains('is_sync_write_format_compatible')));
    expect(
      sql,
      contains('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated'),
    );
    expect(sql, contains('sync_workspace_files_blob_path_owned'));
    expect(sql, contains("user_id::TEXT || '/workspace/'"));
    expect(sql, contains("pg_catalog.strpos(blob_path, '..') = 0"));
  });

  test('wipe and both cipher epochs cover workspace rows and blob paths', () {
    final wipe = sql.substring(
      sql.indexOf('CREATE OR REPLACE FUNCTION public.wipe_own_sync_data('),
    );
    for (final table in [
      'sync_agent_runs',
      'sync_agent_skills',
      'sync_agent_skill_files',
      'sync_tasks',
      'sync_workspace_files',
    ]) {
      expect(wipe, contains('DELETE FROM public.$table'));
    }
    expect(sql, contains('blob_path = \$3'));
    expect(
      RegExp(
        'FROM public.sync_workspace_files\\s+WHERE user_id = current_user_id',
      ).allMatches(sql).length,
      greaterThanOrEqualTo(2),
    );
  });
}
