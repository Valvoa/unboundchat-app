// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/boot_pairing_log.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'provider_fixtures.dart';

const refusals = <String, String>{
  'idempotency_conflict': 'boot_idempotency_conflict',
  'pair_expired': 'boot_pair_expired',
  'pair_used': 'boot_pair_used',
  'quota_exceeded': 'boot_quota_exceeded',
  'unauthenticated': 'boot_unauthenticated',
  'forbidden': 'boot_forbidden',
  'invalid_envelope': 'boot_invalid_envelope',
  'invalid_shape': 'boot_invalid_shape',
  'invalid_encoding': 'boot_invalid_encoding',
  'downgrade_refused': 'boot_downgrade_refused',
  'limit_exceeded': 'boot_limit_exceeded',
  'candidate_rejected': 'boot_candidate_rejected',
  'untrusted_signer': 'boot_untrusted_signer',
  'temporarily_unavailable': 'boot_temporarily_unavailable',
  'mailbox_deleted': 'mailbox_deleted',
  'stale_epoch': 'boot_stale_epoch',
  'guest_admission_disabled': 'guest_admission_disabled',
  'boot_proof_invalid': 'boot_proof_invalid',
  'boot_proof_replayed': 'boot_proof_replayed',
  'guest_quota_device': 'guest_quota_device',
  'guest_quota_network': 'guest_quota_network',
  'guest_quota_global': 'guest_quota_global',
  'rate_limited': 'boot_rate_limited',
  'cloud_binding_quota_exceeded': 'boot_cloud_binding_quota_exceeded',
  'cloud_storage_quota_exceeded': 'boot_cloud_storage_quota_exceeded',
  'cloud_device_quota_exceeded': 'boot_cloud_device_quota_exceeded',
  'cloud_paid_required': 'boot_cloud_paid_required',
  'cloud_authority_unavailable': 'boot_cloud_authority_unavailable',
  'cloud_identity_conflict': 'boot_cloud_identity_conflict',
  'cloud_history_capacity_exceeded': 'boot_cloud_history_capacity_exceeded',
};

void main() {
  for (final refusal in refusals.entries) {
    test(
      'relay refusal ${refusal.key} preserves HTTP and caller codes without a bounded duplicate',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final box = ByocBootMailbox(
          () async => 'PRIVATE_TOKEN',
          adapter: FixtureAdapter(
            (_) => ResponseBody.fromString(
              jsonEncode({'error': refusal.key, 'message': 'PRIVATE_BODY'}),
              400,
            ),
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
            predicate<Object>(
              (error) => bootFailureCode(error) == refusal.value,
            ),
          ),
        );
        expect(
          logs.where(
            (line) =>
                line.contains('event=performance.bounded_operation.failed'),
          ),
          isEmpty,
        );
        expect(
          logs.where((line) => line.contains('event=api.boot_mailbox.failed')),
          hasLength(1),
        );
        for (final event in [
          'api.boot_mailbox.failed',
          'api.provider.failed',
        ]) {
          expect(
            logs,
            contains(
              allOf(
                contains('event=$event'),
                contains('errorCode=${refusal.value}'),
              ),
            ),
          );
        }
        expect(
          logs,
          contains(
            allOf(
              contains('event=api.boot_mailbox.failed'),
              contains('relayError=${refusal.key}'),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('PRIVATE_')));
      },
    );
  }

  for (final reason in {
    'invalid_signature': 'boot_invalid_signature',
    'invalid_key': 'boot_invalid_key',
    'recipient_mismatch': 'boot_recipient_mismatch',
    'limit_exceeded': 'boot_limit_exceeded',
    'candidate_rejected': 'boot_candidate_rejected',
    'untrusted_signer': 'boot_untrusted_signer',
    'pair_expired': 'boot_pair_expired',
    'pair_used': 'boot_pair_used',
    'invalid_shape': 'boot_invalid_shape',
    'invalid_encoding': 'boot_invalid_encoding',
    'recovery_blocked': 'boot_recovery_blocked',
    'downgrade_refused': 'boot_downgrade_refused',
    'PRIVATE_FORMAT_MESSAGE': 'boot_protocol_rejected',
  }.entries) {
    test('local protocol refusal ${reason.key} has a safe distinct code', () {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      bootPairingLog(
        'boot_prepare',
        'failed',
        error: FormatException(reason.key),
      );
      expect(logs.single, contains('errorCode=${reason.value}'));
      expect(logs.join(), isNot(contains('PRIVATE_')));
    });
  }

  test(
    'every known typed refusal has a distinct code outside fallback sentinels',
    () {
      final errors = BootRelayError.values.where(
        (e) => e != BootRelayError.other && e != BootRelayError.unparseable,
      );
      final codes = errors
          .map(
            (e) => ByocException(ByocFailure.unknown, relayError: e).errorCode,
          )
          .toList();
      expect(codes.toSet(), hasLength(codes.length));
      expect(codes, isNot(contains('boot_relay_rejected')));
    },
  );
}
