// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/boot_pairing_actions.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_checkpoint.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _privateDetail = 'synthetic-private-pairing-detail';

DioException _guestRefusal() => DioException(
  requestOptions: RequestOptions(path: 'https://mailbox.example'),
  message: _privateDetail,
  error: const ByocException(
    ByocFailure.unknown,
    relayError: BootRelayError.guestAdmissionDisabled,
  ),
);

ManualPairingController _controller({
  required ByocBootPairingOwner Function(String) ownerForOperation,
  required Future<void> Function(ByocBootPairingOwner) onPaired,
  ManualPairingCheckpoint? checkpoint,
}) {
  final controller = ManualPairingController(
    ownerForOperation: ownerForOperation,
    mailbox: (_, _, _, _) async => fail('Unexpected mailbox request'),
    mailboxUrl: 'wss://mailbox.example/e2e/v1',
    releaseBaseUrl: 'https://release.example',
    connectorVersion: '0.3.0',
    onPaired: onPaired,
    checkpoint: checkpoint,
  );
  addTearDown(controller.dispose);
  return controller;
}

void _expectFailure(
  ManualPairingController controller,
  List<String> logs, {
  required String phase,
  required String code,
}) {
  expect(
    controller.state,
    isA<ManualPairingFailed>().having(
      (state) => state.code,
      'code',
      AppErrorCode.byocUnknown,
    ),
  );
  expect(logs, everyElement(isNot(contains(_privateDetail))));
  final event = logs
      .where((line) => line.contains('event=api.hermes_pairing.failed '))
      .single;
  expect(RegExp(r'\bphase=(\S+)').firstMatch(event)?.group(1), phase);
  expect(RegExp(r'\berrorCode=(\S+)').firstMatch(event)?.group(1), code);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
  });

  const protocolCodes = {
    'invalid_signature': AppErrorCode.bootInvalidSignature,
    'invalid_key': AppErrorCode.bootInvalidKey,
    'recipient_mismatch': AppErrorCode.bootRecipientMismatch,
    'recovery_blocked': AppErrorCode.bootRecoveryBlocked,
    'limit_exceeded': AppErrorCode.bootLimitExceeded,
    'candidate_rejected': AppErrorCode.bootCandidateRejected,
    'untrusted_signer': AppErrorCode.bootUntrustedSigner,
    'pair_used': AppErrorCode.bootPairUsed,
    'invalid_shape': AppErrorCode.bootInvalidShape,
    'invalid_encoding': AppErrorCode.bootInvalidEncoding,
    'downgrade_refused': AppErrorCode.bootDowngradeRefused,
  };
  final terminalFailures = <(String, Object, String)>[
    // These messages are allowlisted protocol reasons. The source is private.
    for (final MapEntry(key: reason, value: code) in protocolCodes.entries)
      (reason, FormatException(reason, _privateDetail), code),
    (
      'protocol data limit',
      const FormatException(
        'BYOC user data exceeds provider limit',
        _privateDetail,
      ),
      AppErrorCode.byocUserDataLimit,
    ),
    (
      'unmapped protocol reason',
      const FormatException(_privateDetail),
      AppErrorCode.bootProtocolRejected,
    ),
    (
      'invalid state',
      StateError(_privateDetail),
      AppErrorCode.operationInvalidState,
    ),
    (
      'invalid argument',
      ArgumentError(_privateDetail),
      AppErrorCode.operationInvalidArgument,
    ),
    (
      'file system error',
      const FileSystemException(_privateDetail),
      AppErrorCode.operationFileSystemFailed,
    ),
    (
      'raw socket error',
      const SocketException(_privateDetail),
      AppErrorCode.providerNetworkError,
    ),
    (
      'TLS error',
      const TlsException(_privateDetail),
      AppErrorCode.providerTlsFailed,
    ),
    (
      'Dio-wrapped guest admission refusal',
      _guestRefusal(),
      AppErrorCode.guestAdmissionDisabled,
    ),
    ('unknown object', Object(), AppErrorCode.byocOperationFailed),
  ];

  for (final (name, error, code) in terminalFailures) {
    test('terminal failure logs $name without changing the state', () async {
      final controller = _controller(
        ownerForOperation: (_) => throw error,
        onPaired: (_) async => fail('Unexpected verified receipt'),
      );
      await controller.start();
      if (error case FormatException(
        :final message,
      ) when !protocolCodes.containsKey(message)) {
        expect(logs, everyElement(isNot(contains(message))));
      }
      _expectFailure(controller, logs, phase: 'failed', code: code);
    });
  }

  test(
    'pin retry logs the guest admission refusal and keeps the state',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      const operationId = '0123456789abcdef0123456789abcdef';
      final checkpoint = ManualPairingCheckpoint(
        SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-manual-pairing-local',
          record: ProtocolRecord.state,
          requireCurrent: () {},
        ),
        'pin-retry',
      );
      await checkpoint.save(operationId, candidateToken: '12' * 32);
      const binding = 'gw-verified';
      SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: binding,
        record: record,
        requireCurrent: () {},
      );
      final stateStore = store(ProtocolRecord.state);
      await stateStore.transaction((state) async {
        state['boot'] = {
          'state': 'paired',
          'setup': {'binding': binding},
        };
      });
      final owner = BootPairingActions(
        store: stateStore,
        keys: BindingKeys(store(ProtocolRecord.authority)),
        now: () => 0,
      );
      var pinAttempts = 0;
      final controller = _controller(
        ownerForOperation: (id) {
          expect(id, operationId);
          return owner;
        },
        onPaired: (_) async {
          pinAttempts++;
          throw _guestRefusal();
        },
        checkpoint: checkpoint,
      );
      await controller.start();
      expect(controller.state, isA<ManualPairingFailed>());
      expect(logs, everyElement(isNot(contains(_privateDetail))));

      logs.clear();
      await controller.retry();
      expect(pinAttempts, 2);
      _expectFailure(
        controller,
        logs,
        phase: 'pin_failed',
        code: AppErrorCode.guestAdmissionDisabled,
      );
    },
  );
}
