// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/telemetry_buffer_store.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final event = LogEvents.agentToolFaultFailed.id;
  final now = DateTime.utc(2026, 11, 22);
  const code = 'arguments_invalid';
  const storageOrigins = {
    'vision_url.fetch.storage.disk_full': 'vision_url_fetch_storage_disk_full',
    'vision_url.fetch.storage.access_denied':
        'vision_url_fetch_storage_access_denied',
    'vision_url.fetch.storage.missing_path':
        'vision_url_fetch_storage_missing_path',
    'vision_url.fetch.storage.file_busy': 'vision_url_fetch_storage_file_busy',
    'vision_url.fetch.storage.read_only': 'vision_url_fetch_storage_read_only',
    'vision_url.fetch.storage.invalid_path':
        'vision_url_fetch_storage_invalid_path',
    'vision_url.fetch.storage.handle_limit':
        'vision_url_fetch_storage_handle_limit',
    'vision_url.fetch.storage.filesystem_io':
        'vision_url_fetch_storage_filesystem_io',
    'vision_url.fetch.storage.filesystem_error':
        'vision_url_fetch_storage_filesystem_error',
    'vision_url.fetch.storage.sqlite_busy':
        'vision_url_fetch_storage_sqlite_busy',
    'vision_url.fetch.storage.sqlite_cannot_open':
        'vision_url_fetch_storage_sqlite_cannot_open',
    'vision_url.fetch.storage.sqlite_io': 'vision_url_fetch_storage_sqlite_io',
    'vision_url.fetch.storage.sqlite_corrupt':
        'vision_url_fetch_storage_sqlite_corrupt',
    'vision_url.fetch.storage.sqlite_constraint':
        'vision_url_fetch_storage_sqlite_constraint',
    'vision_url.fetch.storage.sqlite_error':
        'vision_url_fetch_storage_sqlite_error',
    'vision_url.fetch.storage.skill_revision_conflict':
        'vision_url_fetch_storage_skill_revision_conflict',
    'vision_url.fetch.storage.revision_conflict':
        'vision_url_fetch_storage_revision_conflict',
    'vision_url.fetch.storage.mount_unavailable':
        'vision_url_fetch_storage_mount_unavailable',
    'vision_url.fetch.storage.cache_unavailable':
        'vision_url_fetch_storage_cache_unavailable',
    'vision_url.fetch.storage.source_changed':
        'vision_url_fetch_storage_source_changed',
    'vision_url.fetch.storage.unspecified':
        'vision_url_fetch_storage_unspecified',
  };
  const cases = [
    (
      family: 'dispatcher policy',
      dot: 'dispatcher.dispatch_policy',
      shipped: 'dispatcher_dispatch_policy',
      expected: 'dispatcher_dispatch_policy',
    ),
    (
      family: 'exception arguments',
      dot: 'dispatcher.execute.arguments',
      shipped: 'dispatcher_execute_arguments',
      expected: 'dispatcher_execute_arguments',
    ),
    (
      family: 'exception arguments unknown',
      dot: 'dispatcher.result.arguments.unknown',
      shipped: 'dispatcher_result_arguments_unknown',
      expected: 'dispatcher_result_arguments_unknown',
    ),
    (
      family: 'exception arguments canary',
      dot: 'kernel.executor.arguments.patient_alice_field',
      shipped: 'kernel_executor_arguments_patient_alice_field',
      expected: 'kernel_executor_arguments',
    ),
    (
      family: 'kernel arguments',
      dot: 'kernel.arguments.query',
      shipped: 'kernel_arguments_query',
      expected: 'kernel_arguments_query',
    ),
    (
      family: 'kernel arguments mixed-case field',
      dot: 'kernel.arguments._executeCodeCallId',
      shipped: 'kernel_arguments__execute_code_call_id',
      expected: 'kernel_arguments__execute_code_call_id',
    ),
    (
      family: 'kernel arguments canary',
      dot: 'kernel.arguments.patient_alice_field',
      shipped: 'kernel_arguments_patient_alice_field',
      expected: 'kernel_arguments',
    ),
    (
      family: 'native admission',
      dot: 'round.native_admission.unknown',
      shipped: 'round_native_admission_unknown',
      expected: 'round_native_admission_unknown',
    ),
    (
      family: 'native admission built-in field',
      dot: 'round.native_admission.urls',
      shipped: 'round_native_admission_urls',
      expected: 'round_native_admission_urls',
    ),
    (
      family: 'native admission canary',
      dot: 'round.native_admission.patient_alice_field',
      shipped: 'round_native_admission_patient_alice_field',
      expected: 'round_native_admission',
    ),
    (
      family: 'web extractor',
      dot: 'web_extractor.cache_publication',
      shipped: 'web_extractor_cache_publication',
      expected: 'web_extractor_cache_publication',
    ),
    (
      family: 'web extractor storage',
      dot: 'web_extractor.cache_publication.storage.disk_full',
      shipped: 'web_extractor_cache_publication_storage_disk_full',
      expected: 'web_extractor_cache_publication_storage_disk_full',
    ),
    (
      family: 'web extractor arguments canary',
      dot: 'web_extractor.html.arguments.patient_alice_field',
      shipped: 'web_extractor_html_arguments_patient_alice_field',
      expected: 'web_extractor_html_arguments',
    ),
    (
      family: 'native admission open field',
      dot: 'round.native_admission.review_open_probe',
      shipped: 'round_native_admission_review_open_probe',
      expected: 'round_native_admission',
    ),
    (
      family: 'shipped token sentinel',
      dot: 'invalid_token',
      shipped: 'invalid_token',
      expected: 'invalid_token',
    ),
    (
      family: 'unrelated origin',
      dot: 'invented.origin',
      shipped: 'invented_origin',
      expected: 'unknown',
    ),
  ];

  for (final example in [
    ...cases,
    for (final entry in storageOrigins.entries)
      (
        family: 'vision fetch storage',
        dot: entry.key,
        shipped: entry.value,
        expected: entry.value,
      ),
  ]) {
    for (final replay in [false, true]) {
      final path = replay ? 'replay' : 'live';
      test('${example.family} survives $path as ${example.expected}', () async {
        SharedPreferences.setMockInitialValues({
          AnalyticsService.enabledPreferenceKey: true,
          'analytics_enabled_explicit': true,
          if (replay)
            SharedPreferencesTelemetryBufferStore.preferenceKey: jsonEncode({
              'version': 1,
              'rows': [
                {
                  'event': event,
                  'level': 'error',
                  'error_code': code,
                  'client_row_id': '00000000-0000-4000-8000-000000000301',
                  'device_id': 'legacy-device',
                  'stack_digest': null,
                  'session_id': null,
                  'device_model': null,
                  'os_version': null,
                  'app_version': '1.5.244+1',
                  'buffered_at': now.toIso8601String(),
                  'fields': {'origin': example.shipped},
                },
              ],
            }),
        });
        final sent = <Map<String, dynamic>>[];
        final analytics = AnalyticsService(
          emitRemotely: true,
          clock: () => now,
          authBootstrap: () async => null,
          rpc: (name, params) async {
            if (params['p_event'] == event) {
              expect(name, 'record_app_log_v2');
              sent.add(Map.of(params));
              // Leave the live row queued so both boundaries can be checked.
              if (!replay) throw const SocketException('offline');
            }
            return 'recorded';
          },
        );
        addTearDown(analytics.dispose);
        await analytics.initialize();
        if (!replay) {
          await analytics.logEvent(
            event,
            level: LogLevel.error,
            errorCode: code,
            fields: {'origin': LogValue.token(example.dot)},
          );
        }
        final row = analytics.pendingLogsForTesting.single;
        if (replay) await analytics.flushForTesting();

        expect(
          [row['fields'], sent.single['p_fields']],
          everyElement(containsPair('origin', example.expected)),
          reason: '$path queued/restored row and RPC origin',
        );
        expect(row, containsPair('error_code', code));
        expect(sent.single, containsPair('p_error_code', code));
      });
    }
  }

  test('queued live fault drains with its origin and row id', () async {
    SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: true,
      'analytics_enabled_explicit': true,
    });
    var clock = now;
    final sent = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      clock: () => clock,
      authBootstrap: () async => null,
      rpc: (name, params) async {
        if (params['p_event'] == event) {
          expect(name, 'record_app_log_v2');
          sent.add(Map.of(params));
          if (sent.length == 1) throw const SocketException('offline');
        }
        return 'recorded';
      },
    );
    addTearDown(analytics.dispose);
    await analytics.initialize();
    await analytics.logEvent(
      event,
      level: LogLevel.error,
      errorCode: code,
      fields: {'origin': LogValue.token('round.native_admission.urls')},
    );

    final queued = analytics.pendingLogsForTesting.single;
    expect(sent, hasLength(1));
    clock = clock.add(const Duration(minutes: 2));
    await analytics.flushForTesting();

    expect(sent, hasLength(2));
    expect(sent.last['p_client_row_id'], queued['client_row_id']);
    expect(
      sent.last['p_fields'],
      containsPair('origin', 'round_native_admission_urls'),
    );
    expect(analytics.pendingLogsForTesting, isEmpty);
  });
}
