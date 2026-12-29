// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/core/errors/exceptions.dart';

import '../../../tool/generate_failure_alert_registry.dart' as generator;
import '../../helpers/public_copy.dart';

Set<String> sqlValues(String source, String kind) {
  // A snapshot may share a migration with RPC definitions. Inspect only the
  // seed CTE, rather than treating unrelated SQL tuples as registry entries.
  final seed =
      RegExp(
        r'WITH registry\(kind, token\) AS \(VALUES(.*?)\), upserted AS',
        dotAll: true,
      ).firstMatch(source)?.group(1) ??
      '';
  return RegExp(
    "\\('$kind', '([^']+)'\\)",
  ).allMatches(seed).map((match) => match.group(1)!).toSet();
}

const valuesScheduledEvents = {
  'scheduled.cloud_account_maintenance.failed',
  'scheduled.unboundchat_account_deletion_v1.failed',
  'scheduled.unboundchat_ai_report_content_purge_v1.failed',
  'scheduled.unboundchat_app_logs_retention_v1.failed',
  'scheduled.unboundchat_developer_contact_retention_v1.failed',
  'scheduled.unboundchat_engagement_retention_v1.failed',
  'scheduled.unboundchat_error_rate_anomaly_v1.failed',
  'scheduled.unboundchat_failure_alerts_v1.failed',
  'scheduled.unboundchat_free_tier_reservation_reaper_v1.failed',
  'scheduled.unboundchat_sync_blob_cleanup_v1.failed',
  'scheduled.unboundchat_sync_notification_expiry_v1.failed',
};
const valuesScheduledCodes = {
  'scheduled_job_failed',
  'scheduled_job_inactive',
  'scheduled_job_late',
  'scheduled_job_missing',
};

void main() {
  test('composite migration keeps registry generation idempotent', () {
    const seed =
        'WITH registry(kind, token) AS (VALUES\n'
        "('event', 'chat.turn.first_token')\n), upserted AS (SELECT 1);\n"
        'COMMIT;\n';
    expect(sqlValues("SELECT ('event', 'private-decoy');\n$seed", 'event'), {
      'chat.turn.first_token',
    });
    expect(
      generator.nextRegistryMigration(
        {
          '20261115200309_builtin_agent_counters_failure_alert_registry.sql':
              'BEGIN;\nSELECT 1;\n$seed',
        },
        'BEGIN;\n$seed',
        DateTime.utc(2026, 11, 15),
      ),
      isNull,
    );
  });
  test('production agent fault and fallback codes are registered', () {
    expect(generator.readCodes(), contains(AppErrorCode.webEmptyContent));
    final events = generator.readEvents();
    final codes = generator.readCodes();
    for (final pair in [
      ('agent.capability_execution.failed', AppErrorCode.webEmptyContent),
      ('agent.tool_fault.failed', AppErrorCode.webEmptyContent),
      ('agent.capability_execution.failed', 'storage_failed'),
      ('agent.tool_fault.failed', 'storage_failed'),
      (
        'agent.runtime_cron_tick.failed',
        AppErrorCode.agentCronFailureUnclassified,
      ),
      ('agent.runtime_cron_tick.failed', AppErrorCode.agentCronFileLocked),
      ('sync.cycle.failed', AppErrorCode.syncNetworkErrorWillRetry),
    ]) {
      expect(events, contains(pair.$1));
      expect(codes, contains(pair.$2));
    }
    final relay = File(
      'relay/src/failure-alert-registry.ts',
    ).readAsStringSync();
    for (final code in [
      'empty_content',
      'network_error_will_retry',
      'url_contains_secret',
      'web_extract_failed',
      'redirect_invalid',
      'redirect_limit',
      'redirect_permission_required',
      'unsupported_content_type',
      'pdf_too_large',
      'pdf_invalid_content',
      'page_too_large',
      'binary_content',
      'web_extract_cache_unavailable',
      'outcome_unknown',
      'deadline_exceeded',
      'invalid_url',
      'host_unresolved_or_blocked',
      'network_failed',
      'response_format_invalid',
      'parser_failed',
      'cleanup_failed',
      'http_not_found',
      'http_gone',
      'http_forbidden',
      'http_rate_limited',
      'http_server_error',
      'http_error',
      'page_not_found',
      'page_error',
      'too_large',
      'http_403',
      'not_found',
      'network_unreachable',
      'model_provider_error',
      'unknown_agent',
    ]) {
      expect(relay, contains('"$code"'), reason: code);
    }
  });
  test(
    'generator appends changed snapshots and leaves applied history intact',
    () {
      const oldName = '20261030120000_failure_alert_registry.sql';
      final history = {
        oldName: 'old snapshot',
        '20261031120000_other.sql': 'unrelated migration',
      };
      final now = DateTime.utc(2026, 10, 30);
      expect(
        generator.nextRegistryMigration(history, 'old snapshot', now),
        isNull,
      );
      final next = generator.nextRegistryMigration(
        history,
        'new snapshot',
        now,
      );
      expect(next, '20261031120001_failure_alert_registry.sql');
      expect(history[oldName], 'old snapshot');
      expect(
        generator.nextRegistryMigration(
          {oldName: 'old snapshot'},
          'new snapshot',
          DateTime.utc(2026, 10, 30, 12, 0, 0, 999),
        ),
        '20261030120001_failure_alert_registry.sql',
      );
      expect(
        generator.nextRegistryMigration(
          {...history, next!: 'new snapshot'},
          'new snapshot',
          now,
        ),
        isNull,
      );
      expect(
        generator.nextRegistryMigration(
          {...history, next: 'new snapshot'},
          'old snapshot',
          now,
        ),
        '20261031120002_failure_alert_registry.sql',
      );
      expect(
        generator.nextRegistryMigration({}, 'first', now),
        '20261030000000_failure_alert_registry.sql',
      );
    },
  );
  test(
    'failure alert SQL and dispatcher seeds exactly match app registries',
    () {
      final events = LogEvents.values.map((e) => e.id).toSet();
      final codes = generator.readCodes();
      final snapshots =
          Directory('supabase/migrations')
              .listSync()
              .whereType<File>()
              .where(
                (file) => file.path.endsWith('_failure_alert_registry.sql'),
              )
              .toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      expect(snapshots, isNotEmpty);
      final sql = snapshots.last.readAsStringSync();
      expect(
        File(
          'supabase/migrations/20261029120000_failure_alerts.sql',
        ).readAsStringSync(),
        isNot(contains('BEGIN GENERATED FAILURE REGISTRY')),
      );
      expect(sqlValues(sql, 'event'), {...events, ...valuesScheduledEvents});
      expect(sqlValues(sql, 'code'), {...codes, ...valuesScheduledCodes});
      final relay = File(
        'relay/src/failure-alert-registry.ts',
      ).readAsStringSync();
      final lists = RegExp(r'\[([^\]]*)\]').allMatches(relay).toList();
      Set<String> values(int index) => RegExp(
        r'"([^"]+)"',
      ).allMatches(lists[index].group(1)!).map((m) => m.group(1)!).toSet();
      expect(values(0), events);
      expect(values(1), codes);
      expect(values(2), valuesScheduledEvents);
      expect(values(3), valuesScheduledCodes);
      final sortedEvents = events.toList()..sort();
      final sortedCodes = codes.toList()..sort();
      expect(
        withoutLicenceLine(relay),
        generator.renderRelayRegistry(sortedEvents, sortedCodes),
      );
    },
  );
}
