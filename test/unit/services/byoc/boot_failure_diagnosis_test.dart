// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/async/bounded.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/boot_pairing_log.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/cloud_http.dart';
import 'package:unboundchat/services/byoc/cloud_init_renderer.dart';
import 'package:unboundchat/services/byoc/file_provisioning_store.dart';
import 'package:unboundchat/services/byoc/hetzner_cloud_client.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import 'provider_fixtures.dart';

const operation = '0123456789abcdef';
const tokenCanary = 'byoc_token_canary_42_private';

class _JournalFile extends Mock implements File {}

void main() {
  for (final reason in [
    'operation_id_invalid',
    'resource_id_invalid',
    'bootstrap_profile_invalid',
    'journal_lock_required',
    'journal_version_unsupported',
    'firewall_ambiguous',
    'server_identity_mismatch',
  ]) {
    test(
      'state conflict $reason survives caller and bounded diagnostics',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        Future<void> trigger() async {
          switch (reason) {
            case 'operation_id_invalid':
              resourceName('PRIVATE_INVALID_OPERATION');
            case 'resource_id_invalid':
              numericId('PRIVATE_INVALID_ID');
            case 'bootstrap_profile_invalid':
              CloudInitRenderer().render(
                const CloudInitParameters(
                  connectorVersion: '1.0.0',
                  connectorSha256: '',
                  hermesCommit: '',
                  profileName: 'PRIVATE INVALID PROFILE',
                ),
                maxBytes: 32768,
              );
            case 'journal_lock_required':
              await FileProvisioningStore(File('build/unused-journal')).read();
            case 'journal_version_unsupported':
              final root = await Directory(
                'build',
              ).createTemp('journal-version-');
              addTearDown(() => root.delete(recursive: true));
              final file = File('${root.path}/journal.json');
              await file.writeAsString(
                '{"version":99,"private":"PRIVATE_CANARY"}',
              );
              final store = FileProvisioningStore(file);
              await store.exclusive(store.read);
            default:
              final client = HetznerCloudClient(
                adapter: FixtureAdapter(
                  (_) => reply(
                    reason == 'firewall_ambiguous'
                        ? {
                            'firewalls': [{}, {}],
                          }
                        : {
                            'servers': [
                              {'name': 'PRIVATE_FOREIGN_RESOURCE'},
                            ],
                          },
                  ),
                ),
              );
              addTearDown(client.close);
              if (reason == 'firewall_ambiguous') {
                await client.findFirewall(tokenCanary, operation);
              } else {
                await client.findServer(tokenCanary, operation);
              }
          }
        }

        await expectLater(
          bounded(
            Future<void>.sync(() async {
              try {
                await trigger();
              } on Object catch (error) {
                bootPairingLog('triage_conflict', 'failed', error: error);
                rethrow;
              }
            }),
            within: const Duration(seconds: 1),
            onTimeout: LogEvents.performanceBoundedOperationTimedOut,
          ),
          throwsA(isA<ByocException>()),
        );
        for (final event in [
          'api.provider.failed',
          'performance.bounded_operation.failed',
        ]) {
          expect(
            logs,
            contains(
              allOf(
                contains('event=$event'),
                contains('reason=$reason'),
                contains('errorCode=byoc_$reason'),
              ),
            ),
          );
        }
        expect(logs.join(), isNot(contains('PRIVATE_')));
        expect(logs.join(), isNot(contains(tokenCanary)));
      },
    );
  }

  test('mailbox retirement preserves its sub-code when rewrapping', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    late ByocBootMailbox mailbox;
    mailbox = ByocBootMailbox(() async {
      mailbox.retire();
      return 'PRIVATE_TOKEN';
    }, adapter: FixtureAdapter((_) => throw StateError('must not send')));
    addTearDown(mailbox.retire);
    await expectLater(
      mailbox
          .request('wss://mailbox.example/e2e/v1', 'gw-test', 'reserve', {})
          .catchError((Object error) {
            bootPairingLog('manual_reserve', 'failed', error: error);
            throw error;
          }),
      throwsA(
        isA<ByocException>().having(
          (error) => error.reason,
          'reason',
          'mailbox_retired_before_request',
        ),
      ),
    );
    expect(
      logs.where(
        (line) => line.contains('event=performance.bounded_operation.failed'),
      ),
      isEmpty,
    );
    expect(
      logs.where((line) => line.contains('event=api.boot_mailbox.failed')),
      hasLength(1),
    );
    for (final event in ['api.boot_mailbox.failed', 'api.provider.failed']) {
      expect(
        logs,
        contains(
          allOf(
            contains('event=$event'),
            contains('reason=mailbox_retired_before_request'),
            contains('errorCode=byoc_mailbox_retired_before_request'),
          ),
        ),
      );
    }
    expect(logs.join(), isNot(contains('PRIVATE_')));
  });

  test('journal transaction wrapper does not imply a disk failure', () {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    bootPairingLog(
      'byoc_journal',
      'failed',
      error: const ByocException(ByocFailure.unknown),
    );
    expect(logs.single, contains('errorCode=byoc_operation_failed'));
    expect(logs.single, contains('reason=unclassified_byoc_failure'));
  });

  test(
    'journal read-back mismatch retains its exact non-content reason',
    () async {
      final root = await Directory('build').createTemp('journal-diagnosis-');
      addTearDown(() => root.delete(recursive: true));
      final actual = File('${root.path}/journal.json');
      final file = _JournalFile();
      when(() => file.path).thenReturn(actual.path);
      when(() => file.uri).thenReturn(actual.uri);
      when(() => file.parent).thenReturn(root);
      when(() => file.readAsString()).thenAnswer((_) async => 'PRIVATE_CANARY');
      final store = FileProvisioningStore(file);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(
        store.exclusive(() async {
          try {
            await store.save(
              ProvisioningState(
                plan: ProvisioningPlan(
                  operationId: '0123456789abcdef',
                  provider: ByocProvider.hetzner,
                  location: 'fsn1',
                  serverType: 'cx23',
                  image: 'ubuntu-24.04',
                ),
              ),
            );
          } on Object catch (error) {
            bootPairingLog('byoc_journal', 'failed', error: error);
            rethrow;
          }
        }),
        throwsA(
          isA<ByocException>().having(
            (e) => e.errorCode,
            'code',
            'byoc_journal_failed',
          ),
        ),
      );
      final callerFailure = logs.singleWhere(
        (line) => line.contains('operation=byoc_journal '),
      );
      expect(callerFailure, contains('reason=journal_readback_mismatch'));
      expect(callerFailure, contains('errorCode=byoc_journal_failed'));
      expect(
        logs,
        contains(
          allOf(
            contains('operation=byoc_journal_save'),
            contains('state=started'),
          ),
        ),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('operation=byoc_journal_save'),
            contains('stage=readback'),
            contains('errorCode=byoc_journal_failed'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('PRIVATE_CANARY')));
    },
  );

  for (final entry in [
    (400, '{"error":"invalid_shape"}', 'boot_invalid_shape', 'invalid_shape'),
    (400, '{"error":"pair_expired"}', 'boot_pair_expired', 'pair_expired'),
    (429, '{"error":"unknown"}', 'byoc_rate_limited', 'http_rate_limited'),
    (
      503,
      'PRIVATE_CANARY',
      'provider_service_unavailable',
      'response_unparseable',
    ),
    (200, '[]', 'boot_response_invalid', 'response_invalid_shape'),
  ]) {
    test('mailbox and caller preserve ${entry.$4}', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final box = ByocBootMailbox(
        () async => 'PRIVATE_TOKEN',
        adapter: FixtureAdapter(
          (_) => ResponseBody.fromString(entry.$2, entry.$1),
        ),
      );
      addTearDown(box.retire);
      await expectLater(
        box
            .request('wss://mailbox.example/e2e/v1', 'gw-test', 'poll', {})
            .catchError((Object error) {
              bootPairingLog('boot_wait', 'failed', error: error);
              throw error;
            }),
        throwsA(
          isA<ByocException>()
              .having((e) => e.errorCode, 'code', entry.$3)
              .having((e) => e.httpStatus, 'status', entry.$1),
        ),
      );
      for (final event in ['api.boot_mailbox.failed', 'api.provider.failed']) {
        expect(
          logs,
          contains(
            allOf(
              contains('event=$event'),
              contains('reason=${entry.$4}'),
              contains('errorCode=${entry.$3}'),
            ),
          ),
        );
      }
      expect(logs.join(), isNot(contains('PRIVATE_')));
    });
  }

  test('transport deadline stays unknown at the mailbox owner', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final box = ByocBootMailbox(
      () async => 'PRIVATE_TOKEN',
      adapter: FixtureAdapter(
        (request) => throw DioException(
          requestOptions: request,
          type: DioExceptionType.receiveTimeout,
          message: 'PRIVATE_CANARY',
        ),
      ),
    );
    addTearDown(box.retire);
    await expectLater(
      box.request('wss://mailbox.example/e2e/v1', 'gw-test', 'poll', {}),
      throwsA(
        isA<ByocException>().having(
          (e) => e.errorCode,
          'code',
          'provider_timeout',
        ),
      ),
    );
    expect(
      logs,
      contains(
        allOf(contains('timed_out'), contains('errorCode=provider_timeout')),
      ),
    );
    expect(logs.join(), isNot(contains('.failed')));
    expect(logs.join(), isNot(contains('PRIVATE_')));
  });

  test(
    'transport failure is retained without the Dio request or message',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final box = ByocBootMailbox(
        () async => 'PRIVATE_TOKEN',
        adapter: FixtureAdapter(
          (request) => throw DioException(
            requestOptions: request,
            type: DioExceptionType.connectionError,
            message: 'PRIVATE_CANARY',
          ),
        ),
      );
      addTearDown(box.retire);
      await expectLater(
        box.request('wss://mailbox.example/e2e/v1', 'gw-test', 'poll', {}),
        throwsA(isA<ByocException>()),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.boot_mailbox.failed'),
            contains('reason=transport_error'),
            contains('errorCode=provider_network_error'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('PRIVATE_')));
    },
  );
}
