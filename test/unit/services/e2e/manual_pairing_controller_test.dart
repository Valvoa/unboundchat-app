// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/e2e/application/boot_pairing_actions.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_checkpoint.dart';
import 'package:unboundchat/features/e2e/domain/boot_pairing_protocol.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/manual_pairing_clock.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../byoc/provider_fixtures.dart';

const _url = 'wss://mailbox.example/e2e/v1';

class _Harness {
  int now = 1792584000000;
  final owners = <BootPairingActions>[];
  final operations = <String>[];
  final logs = <String>[];
  final capabilities = <String>[];
  final stages = <Type>[];
  final reserved = Completer<void>();
  final polled = Completer<void>();
  final poll = Completer<Map<String, dynamic>>();
  Object? reserveError, pollError, pinError, cancelError;
  Map<String, dynamic>? input;
  int pins = 0, cancels = 0;
  bool detached = false;
  late ManualPairingController controller;
  _Harness({
    BootMailboxRequest? mailbox,
    Duration? deadline,
    String? baseUrl,
    String? connectorVersion,
    ManualPairingCheckpoint? checkpoint,
    int? Function(String)? relayNow,
  }) {
    AppLogger.instance.installSessionSink(logs.add);
    controller = ManualPairingController(
      checkpoint: checkpoint,
      ownerForOperation: (operationId) {
        final binding = 'gw-byoc-$operationId';
        SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: binding,
          record: record,
          requireCurrent: () {},
        );
        final owner = BootPairingActions(
          store: store(ProtocolRecord.state),
          keys: BindingKeys(store(ProtocolRecord.authority)),
          now: () => now,
          relayNow: relayNow,
          // This harness advances its fake epoch explicitly. Keep elapsed time
          // on that same fake timeline, independent of test process runtime.
          clock: ManualPairingClock(
            wallNow: () => now,
            elapsed: () => Duration(milliseconds: now),
          ),
        );
        owners.add(owner);
        return owner;
      },
      mailbox: mailbox ?? request,
      mailboxUrl: _url,
      releaseBaseUrl: baseUrl,
      connectorVersion: connectorVersion,
      now: () => DateTime.fromMillisecondsSinceEpoch(now),
      reservationDeadline: deadline ?? const Duration(seconds: 2),
      pollInterval: Duration.zero,
      onPaired: (owner) async {
        if (pinError != null) throw pinError!;
        final actions = owner as BootPairingActions;
        await HermesE2eGatewayStore(
          identity: const LocalDataIdentity.guest(),
          requireCurrent: () {},
        ).paired(actions.store, url: _url, routing: 'hosted');
        pins++;
      },
    );
    controller.addListener(() {
      stages.add(controller.state.runtimeType);
      if (controller.state case ManualPairingWaitingForServer(:final command)) {
        capabilities.add(command.split("'")[1]);
      }
    });
    addTearDown(() async {
      if (!detached) {
        await controller.cancel();
        controller.dispose();
      }
      AppLogger.instance.clearSessionSink();
    });
  }
  Future<Map<String, dynamic>> request(
    String url,
    String binding,
    String operation,
    Map<String, dynamic> body,
  ) async {
    operations.add(operation);
    if (operation == 'grant') {
      input = body;
      capabilities.add((await owners.last.pending())['secret'] as String);
      if (reserveError != null) throw reserveError!;
      return {
        'type': 'boot_grant',
        'grant': '31' * 32,
        'candidate_token': '32' * 32,
      };
    }
    if (operation == 'reserve') {
      if (!reserved.isCompleted) reserved.complete();
      return {'type': 'reserved'};
    }
    if (operation == 'server') return {'type': 'server_bound'};
    if (operation == 'reject') return {'type': 'rejected'};
    if (operation == 'poll') {
      if (!polled.isCompleted) polled.complete();
      if (pollError != null) throw pollError!;
      return poll.future;
    }
    if (operation == 'cancel') {
      cancels++;
      if (cancelError != null) throw cancelError!;
      return {'type': 'cancelled'};
    }
    throw StateError('Unexpected operation');
  }

  void failureLog(String phase, String code, String type) {
    expect(
      logs.any(
        (s) =>
            s.contains('operation=manual_pairing') &&
            s.contains('phase=$phase') &&
            s.contains('errorCode=$code') &&
            s.contains('errorRuntimeType=$type'),
      ),
      isTrue,
      reason: logs.join('\n'),
    );
  }

  Future<void> noSecret() async {
    final text = logs.join('\n');
    for (final owner in owners) {
      final boot = (await owner.store.readSnapshot())['boot'];
      expect(boot.containsKey('secret'), isFalse);
    }
    for (final capability in capabilities) {
      expect(text, isNot(contains(capability)));
    }
    expect(text, isNot(contains('ubp1.')));
    expect(text, isNot(contains('32' * 32)));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test(
    'corrupt restart discovery fails closed and logs without content',
    () async {
      final checkpoint = ManualPairingCheckpoint(
        SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-manual-pairing-local',
          requireCurrent: () {},
        ),
        'new',
      );
      await checkpoint.store.transaction((s) async {
        s['operations'] = {
          'new': {'operationId': 'PRIVATE_CHECKPOINT_CONTENT'},
        };
      });
      final h = _Harness(checkpoint: checkpoint);
      await h.controller.start();
      expect(h.controller.state, isA<ManualPairingFailed>());
      expect(h.operations, isEmpty);
      h.failureLog('failed', AppErrorCode.bootInvalidShape, 'FormatException');
      await h.controller.cancel();
      h.failureLog(
        'retire_failed',
        AppErrorCode.bootInvalidShape,
        'FormatException',
      );
      expect(h.logs.join(), isNot(contains('PRIVATE_CHECKPOINT_CONTENT')));
    },
  );

  test('late checkpoint cleanup cannot erase a replacement setup', () async {
    final checkpoint = ManualPairingCheckpoint(
      SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: 'gw-manual-pairing-local',
        requireCurrent: () {},
      ),
      'new',
    );
    await checkpoint.save('01' * 16, candidateToken: '02' * 32);
    await checkpoint.save('03' * 16, candidateToken: '04' * 32);
    await checkpoint.clear('01' * 16);
    expect((await checkpoint.read())!['operationId'], '03' * 16);
    await checkpoint.clear('03' * 16);
    expect(await checkpoint.read(), isNull);
  });

  for (final error in <LoggableError>[
    const ByocException(
      ByocFailure.agentLimitReached,
      httpStatus: 429,
      relayError: BootRelayError.quotaExceeded,
    ),
    const BootAdmissionException(BootAdmissionFailure.deviceQuota),
    const BootAdmissionException(BootAdmissionFailure.networkQuota),
    const BootAdmissionException(BootAdmissionFailure.globalQuota),
  ]) {
    test('limit ${error.errorCode} reaches manual failure and logs', () async {
      final h = _Harness()..reserveError = error;
      await h.controller.start();
      expect((h.controller.state as ManualPairingFailed).code, error.errorCode);
      h.failureLog('failed', error.errorCode, 'ApplicationError');
      expect(h.pins, 0);
      expect(h.operations, isNot(contains('reserve')));
      await h.noSecret();
    });
  }
  test('waiting command pins the connector before the pair code', () async {
    final version = ByocReleasePins.current!.connectorVersion;
    final h = _Harness(connectorVersion: version);
    final running = h.controller.start();
    await h.polled.future;
    try {
      final state = h.controller.state as ManualPairingWaitingForServer;
      expect(
        state.command,
        "curl -fsSL https://unboundchat.net/connector/install.sh | sh -s -- --version $version --user --pair '${h.capabilities.last}'",
      );
      expect(
        h.logs.join(),
        isNot(contains('api.manual_pair_command.degraded')),
      );
    } finally {
      await h.controller.cancel();
      h.poll.complete({'candidates': []});
      await running;
    }
    await h.noSecret();
  });

  test('without a pin the old command logs a value-free fallback', () async {
    final h = _Harness();
    final running = h.controller.start();
    await h.polled.future;
    try {
      final state = h.controller.state as ManualPairingWaitingForServer;
      expect(
        state.command,
        "curl -fsSL https://unboundchat.net/connector/install.sh | sh -s -- --user --pair '${h.capabilities.last}'",
      );
      final events = h.logs.where(
        (line) => line.contains('event=api.manual_pair_command.degraded'),
      );
      expect(events, hasLength(1));
      expect(
        events.single.trim(),
        endsWith('api.manual_pair_command.degraded'),
      );
    } finally {
      await h.controller.cancel();
      h.poll.complete({'candidates': []});
      await running;
    }
    await h.noSecret();
  });

  for (final failPin in [false, true]) {
    test(
      failPin
          ? 'production manual pin failure retries registry persistence without reenrollment'
          : 'production manual controller pins the real hosted connector through the relay',
      () async {
        final dir = await Directory(
          'build/manual-pairing-tests',
        ).create(recursive: true);
        final home = await dir.createTemp('dart-controller-');
        addTearDown(() => home.delete(recursive: true));
        final process = await Process.start('bun', [
          'test/support/manual_pairing_bridge.ts',
        ]);
        final output = StreamIterator(
          utf8.decoder.bind(process.stdout).transform(const LineSplitter()),
        );
        final errors = utf8.decoder.bind(process.stderr).join();
        addTearDown(() async {
          await process.stdin.close();
          expect(await process.exitCode, 0, reason: await errors);
          await output.cancel();
        });
        // Process.start does not wait for Bun to load the connector and relay.
        // Keep that startup outside the controller's reservation deadline.
        expect(
          await output.moveNext(),
          isTrue,
          reason: 'Manual pairing bridge closed before readiness',
        );
        expect(
          jsonDecode(output.current),
          {'ready': true},
          reason: 'Manual pairing bridge did not signal readiness',
        );
        var bridgeStage = 'ready';
        late _Harness h;
        h = _Harness(
          mailbox: (url, binding, operation, body) async {
            bridgeStage = operation;
            if (operation == 'grant') {
              h.input = body;
              h.capabilities.add(
                (await h.owners.last.pending())['secret'] as String,
              );
            }
            final state = h.controller.state;
            process.stdin.writeln(
              jsonEncode({
                'operation': operation,
                'body': body,
                'binding': binding,
                if (operation == 'server') 'home': home.absolute.path,
                if (operation == 'server')
                  'code': (state as ManualPairingWaitingForServer).command
                      .split("'")[1],
              }),
            );
            expect(
              await output.moveNext(),
              isTrue,
              reason: 'Manual pairing bridge closed during $operation',
            );
            final reply = protocolMap(jsonDecode(output.current));
            expect(
              reply['error'],
              isNull,
              reason:
                  'Manual pairing bridge $operation failed at ${reply['stage']}',
            );
            return protocolMap(reply['result']);
          },
        );
        h.now = DateTime.now().millisecondsSinceEpoch;
        if (failPin) h.pinError = StateError('private-pin-capability');
        await h.controller.start();
        if (failPin) {
          expect(h.controller.state, isA<ManualPairingFailed>());
          h.failureLog(
            'failed',
            AppErrorCode.operationInvalidState,
            'StateError',
          );
          expect((await h.owners.single.pending())['state'], 'paired');
          h.pinError = StateError('private-pin-retry-capability');
          await h.controller.retry();
          h.failureLog(
            'pin_failed',
            AppErrorCode.operationInvalidState,
            'StateError',
          );
          h.pinError = TimeoutException('private-pin-timeout-capability');
          await h.controller.retry();
          expect(h.controller.state, isA<ManualPairingTimedOut>());
          h.failureLog(
            'pin_failed',
            AppErrorCode.providerTimeout,
            'TimeoutException',
          );
          h.pinError = null;
          h.now += 600001;
          await h.controller.retry();
          expect(h.owners, hasLength(1));
          expect(h.logs.join(), isNot(contains('private-pin')));
        }
        expect(
          h.controller.state,
          isA<ManualPairingPaired>(),
          reason: 'Manual pairing stopped after bridge stage $bridgeStage',
        );
        expect(h.stages, [
          ManualPairingReserving,
          ManualPairingWaitingForServer,
          ManualPairingVerifying,
          if (failPin) ...[
            ManualPairingFailed,
            ManualPairingVerifying,
            ManualPairingFailed,
            ManualPairingVerifying,
            ManualPairingTimedOut,
            ManualPairingVerifying,
          ],
          ManualPairingPaired,
        ]);
        final binding = h.input!['setup']['binding'];
        final gateways = await HermesE2eGatewayStore(
          identity: const LocalDataIdentity.guest(),
          requireCurrent: () {},
        ).gateways();
        expect(gateways[binding], {
          'mode': 'e2e_v1',
          'url': _url,
          'routing': 'hosted',
        });
        final snapshot = await h.owners.single.store.readSnapshot();
        expect(snapshot['list']['body']['connector']['admin'], false);
        expect(snapshot['boot']['state'], 'paired');
        expect(snapshot['mode'], 'e2e_v1');
        expect(h.pins, 1);
        await h.noSecret();
      },
    );
  }

  test(
    'rejected candidates restore waiting and log the rejection without content',
    () async {
      var delivered = false;
      late _Harness h;
      h = _Harness(
        mailbox: (url, binding, operation, body) async {
          if (operation == 'poll' && !delivered) {
            delivered = true;
            return {
              'candidates': [
                {'envelope': <String, dynamic>{}},
              ],
            };
          }
          return h.request(url, binding, operation, body);
        },
      );
      final running = h.controller.start();
      await h.polled.future;
      expect(h.controller.state, isA<ManualPairingWaitingForServer>());
      expect(h.stages, [
        ManualPairingReserving,
        ManualPairingWaitingForServer,
        ManualPairingVerifying,
        ManualPairingWaitingForServer,
      ]);
      expect(
        h.logs.any(
          (s) =>
              s.contains('operation=boot_candidate') &&
              s.contains('errorCode=byoc_state_conflict') &&
              s.contains('errorRuntimeType=FormatException') &&
              s.contains('reason=candidate_rejected'),
        ),
        isTrue,
      );
      await h.controller.cancel();
      h.poll.complete({'candidates': []});
      await running;
      await h.noSecret();
    },
  );

  test('absolute expiry bounds even a mailbox that never answers', () async {
    late _Harness h;
    h = _Harness(
      mailbox: (url, binding, operation, body) async {
        final result = h.request(url, binding, operation, body);
        if (operation == 'reserve') h.now += 599970;
        return result;
      },
    );
    await h.controller.start();
    expect(h.controller.state, isA<ManualPairingExpired>());
    h.failureLog('expired', AppErrorCode.bootPairExpired, 'TimeoutException');
    expect(h.pins, 0);
    h.poll.complete({'receipt': <String, dynamic>{}});
    await Future<void>.delayed(Duration.zero);
    expect(h.pins, 0);
    await h.noSecret();
  });

  for (final restart in [false, true]) {
    testWidgets(
      'committed receipt survives expiry and ${restart ? 'restart' : 'retry'}',
      (tester) async {
        final checkpoint = restart
            ? ManualPairingCheckpoint(
                SecureProtocolStore(
                  identity: const LocalDataIdentity.guest(),
                  binding: 'gw-manual-pairing-local',
                  requireCurrent: () {},
                ),
                'new',
              )
            : null;
        final connectorKeys = BindingKeys(
          SecureProtocolStore(
            identity: const LocalDataIdentity.guest(),
            binding: 'gw-manual-receipt-connector',
            record: ProtocolRecord.authority,
            requireCurrent: () {},
          ),
        );
        late final Map<String, dynamic> setup, connector, transcript, candidate;
        late final List<int> secret;
        late final list = {'body': bootListBody(transcript)};
        final parked = Completer<void>();
        final delayed = Completer<Map<String, dynamic>>();
        var commitMatches = false;
        Map<String, dynamic>? receipt;
        late _Harness h;

        Future<Map<String, dynamic>> seal(
          String operation,
          Map<String, dynamic> body,
        ) => buildEnvelope(
          {
            'v': 1,
            'mode': 'e2e_v1',
            'binding': setup['binding'],
            'epoch': 1,
            'sender': connector['id'],
            'seq': 1,
            'id': hex(randomBytes(16)),
            'time': h.now,
            'notify_class': 'silent',
            'bucket': 8192,
            'nonce': hex(randomBytes(12)),
            'recipients': [
              {
                'id': setup['device']['id'],
                'key_id': setup['device']['key_id'],
              },
            ],
          },
          {'kind': 'boot_pairing_v1', 'operation': operation, 'body': body},
          list,
          connectorKeys.sign,
        );

        Future<Map<String, dynamic>> mailbox(
          String url,
          String binding,
          String operation,
          Map<String, dynamic> body,
        ) async {
          if (operation == 'poll') {
            h.operations.add(operation);
            if (receipt == null) {
              return {
                'candidates': [candidate],
              };
            }
            if (delayed.isCompleted) return {'receipt': receipt};
            parked.complete();
            return delayed.future;
          }
          if (operation == 'select') {
            h.operations.add(operation);
            final payload = protocolMap(
              await openEnvelope(
                protocolMap(body['envelope']),
                connector['id'],
                await connectorKeys.recipient(),
                list,
              ),
            );
            final commit = protocolMap(payload['body']);
            await verifyBootCommit(commit, secret, h.now);
            final hash = hex(await sha256(canonical(transcript)));
            commitMatches =
                payload['kind'] == 'boot_pairing_v1' &&
                payload['operation'] == 'commit' &&
                canonicalString(commit['transcript']) ==
                    canonicalString(transcript) &&
                body['transcript_hash'] == hash;
            receipt = await seal('result', {
              'transcript_hash': hash,
              'list': commit['list'],
            });
            h.now = (setup['expires'] as int) + 1;
            return {'type': 'selected'};
          }
          final reply = await h.request(url, binding, operation, body);
          if (operation == 'reserve') {
            setup = protocolMap(h.input!['setup']);
            h.now = (setup['expires'] as int) - 5000;
          }
          if (operation == 'server') {
            secret = unhex((await h.owners.single.pending())['secret']);
            connector = await connectorKeys.create();
            transcript = {
              'setup': setup,
              'server_id': body['server_id'],
              'connector': connector,
              'connector_nonce': hex(randomBytes(32)),
            };
            final proofs = await bootProofs(transcript, secret, h.now);
            candidate = {
              'envelope': await seal('announce', {
                'transcript': transcript,
                'connector_proof': proofs['connector_proof'],
                'connector_signature': hex(
                  (await connectorKeys.sign([
                    ...domain('boot-transcript'),
                    ...canonical(transcript),
                  ])).bytes,
                ),
              }),
            };
          }
          return reply;
        }

        _Harness harness() =>
            _Harness(mailbox: mailbox, checkpoint: checkpoint);
        final first = harness();
        h = first;
        var finished = false;
        late final Object? selectedAtTimeout;
        final running = h.controller.start().whenComplete(
          () => finished = true,
        );
        try {
          await tester.pump();
          await tester.pump(Duration.zero);
          expect(receipt != null, isTrue);
          expect(commitMatches, isTrue);
          expect(parked.isCompleted, isTrue);
          await tester.pump(const Duration(milliseconds: 4999));
          expect(finished, isFalse);
          expect(h.controller.state, isA<ManualPairingVerifying>());
          await tester.pump(const Duration(milliseconds: 1));
          expect(finished, isTrue);
          await running;
          expect(h.controller.state, isA<ManualPairingTimedOut>());
          expect(h.operations, isNot(contains('cancel')));
          final pending = await h.owners.single.pending();
          expect(pending['state'], 'expired');
          expect(pending['selected'] != null, isTrue);
          selectedAtTimeout = pending['selected'];
          h.failureLog(
            'timed_out',
            AppErrorCode.providerTimeout,
            'TimeoutException',
          );
        } finally {
          delayed.complete({'receipt': receipt});
          await tester.pump();
        }
        expect(h.controller.state, isA<ManualPairingTimedOut>());
        expect(h.pins, 0);
        final pendingAfterReceipt = await h.owners.single.pending();
        expect(pendingAfterReceipt['state'], 'expired');
        expect(pendingAfterReceipt['selected'] == selectedAtTimeout, isTrue);
        if (restart) {
          final now = h.now;
          h.detached = true;
          h.controller.dispose();
          h = harness()..now = now;
          await h.controller.start();
        } else {
          await h.controller.retry();
        }
        final operations = [...first.operations, if (restart) ...h.operations];
        expect(h.controller.state, isA<ManualPairingPaired>());
        expect(operations.where((op) => op == 'grant'), hasLength(1));
        expect(operations.where((op) => op == 'reserve'), hasLength(1));
        expect(operations.where((op) => op == 'select'), hasLength(1));
        expect(operations, isNot(contains('cancel')));
        expect(h.pins, 1);
        expect(first.pins + (restart ? h.pins : 0), 1);
        if (checkpoint != null) expect(await checkpoint.read() == null, isTrue);
        await h.noSecret();
      },
    );
  }

  test('cancellation racing reserve retires the late admitted route', () async {
    final admission = Completer<Map<String, dynamic>>();
    final entered = Completer<void>();
    late _Harness h;
    h = _Harness(
      mailbox: (url, binding, operation, body) async {
        if (operation == 'reserve') {
          entered.complete();
          return admission.future;
        }
        return h.request(url, binding, operation, body);
      },
    );
    final running = h.controller.start();
    await entered.future;
    await h.controller.cancel();
    admission.complete({'type': 'reserved'});
    await running;
    expect(h.controller.state, isA<ManualPairingCancelled>());
    expect(h.cancels, 2);
    expect(h.pins, 0);
    await h.noSecret();
  });

  test(
    'account admission failure retains its stable code in state and log',
    () async {
      final h = _Harness()
        ..reserveError = const ByocException(ByocFailure.invalidToken);
      await h.controller.start();
      expect(
        (h.controller.state as ManualPairingFailed).code,
        AppErrorCode.byocInvalidToken,
      );
      h.failureLog('failed', AppErrorCode.byocInvalidToken, 'ApplicationError');
      await h.noSecret();
    },
  );

  test('malformed admission grant fails before rendering a command', () async {
    final h = _Harness(
      mailbox: (_, _, operation, _) async =>
          operation == 'grant' ? {'type': 'boot_grant'} : {'type': 'cancelled'},
    );
    await h.controller.start();
    expect(h.controller.state, isA<ManualPairingFailed>());
    expect(h.stages, isNot(contains(ManualPairingWaitingForServer)));
    h.failureLog(
      'failed',
      AppErrorCode.byocGrantResponseInvalid,
      'ApplicationError',
    );
    await h.noSecret();
  });

  test(
    'waiting command uses the build profile and cancel erases it and fences late poll',
    () async {
      final h = _Harness();
      final running = h.controller.start();
      await h.polled.future;
      final state = h.controller.state as ManualPairingWaitingForServer;
      expect(
        state.command,
        startsWith(
          "curl -fsSL https://unboundchat.net/connector/install.sh | sh -s -- --user --pair 'ubp1.",
        ),
      );
      expect(state.command.endsWith("'"), isTrue);
      expect(state.expiresAt.millisecondsSinceEpoch, h.now + 600000);
      await h.controller.cancel();
      h.poll.complete({'receipt': <String, dynamic>{}});
      await running;
      expect(h.controller.state, isA<ManualPairingCancelled>());
      expect(h.pins, 0);
      expect(h.cancels, 1);
      await h.noSecret();
    },
  );

  for (final error in [
    const FormatException('pair_expired'),
    StateError('private-capability'),
    TimeoutException('private-capability'),
  ]) {
    test('reserve ${error.runtimeType} reports a safe typed failure', () async {
      final h = _Harness()..reserveError = error;
      await h.controller.start();
      final expired = error is FormatException;
      expect(
        h.controller.state,
        expired
            ? isA<ManualPairingExpired>()
            : error is TimeoutException
            ? isA<ManualPairingTimedOut>()
            : isA<ManualPairingFailed>(),
      );
      h.failureLog(
        expired
            ? 'expired'
            : error is TimeoutException
            ? 'timed_out'
            : 'failed',
        expired
            ? AppErrorCode.bootPairExpired
            : error is TimeoutException
            ? AppErrorCode.providerTimeout
            : AppErrorCode.operationInvalidState,
        error.runtimeType.toString(),
      );
      expect(h.logs.join(), isNot(contains('private-capability')));
      await h.noSecret();
    });
  }
  test(
    'invalid release base fails closed and logs without allocating',
    () async {
      final h = _Harness(baseUrl: 'https://bad.example/\$(private)');
      await h.controller.start();
      expect(h.controller.state, isA<ManualPairingFailed>());
      expect(h.owners, isEmpty);
      h.failureLog('failed', AppErrorCode.bootInvalidShape, 'FormatException');
    },
  );
  test('expiry ends the wait, erases capability and logs the cause', () async {
    final h = _Harness();
    final running = h.controller.start();
    await h.polled.future;
    h.now += 600000;
    h.poll.complete({'candidates': []});
    await running;
    expect(h.controller.state, isA<ManualPairingExpired>());
    h.failureLog('expired', AppErrorCode.bootPairExpired, 'FormatException');
    await h.noSecret();
  });
  test(
    'offline wait expiry is one record and one joinable poll error',
    () async {
      late _Harness h;
      var polls = 0;
      // The real mailbox and DNS failure, as on a phone without network.
      final box = ByocBootMailbox(
        () async => null,
        adapter: FixtureAdapter((_) {
          // The fifth failed poll is the last one inside the signed window.
          if (++polls == 5) h.now += 600000;
          throw const SocketException('Failed host lookup');
        }),
      );
      addTearDown(box.retire);
      final mailbox = diagnoseBootPolls(
        (url, binding, operation, body) => operation == 'poll'
            ? box.request(url, binding, operation, body)
            : h.request(url, binding, operation, body),
        (binding) =>
            h.owners.where((owner) => owner.store.binding == binding).last,
      );
      h = _Harness(mailbox: mailbox);
      await h.controller.start();
      expect(h.controller.state, isA<ManualPairingExpired>());
      expect(polls, 5);
      // \b keeps operation=boot_poll apart from operation=boot_poll_retry.
      final poll = RegExp(r'operation=boot_poll\b');
      Iterable<String> lines(String event, [Pattern? field]) => h.logs.where(
        (line) =>
            line.contains('event=$event') &&
            (field == null || line.contains(field)),
      );
      final terminal = lines('api.hermes_pairing.timed_out');
      expect(terminal, hasLength(1), reason: h.logs.join('\n'));
      expect(
        terminal.single,
        allOf(
          contains('phase=expired'),
          contains('errorCode=${AppErrorCode.bootPairExpired}'),
          contains('pollFailures=5'),
        ),
      );
      expect(lines('performance.bounded_operation.failed'), isEmpty);
      expect(lines('api.hermes_pairing.failed'), isEmpty);
      expect(
        lines('api.hermes_connect.degraded', 'operation=boot_cancel_state'),
        isEmpty,
      );
      expect(lines('api.hermes_path.observed', 'operation=boot_cancel_state'), [
        contains('state=expired'),
      ]);
      final pollErrors = lines('api.boot_mailbox.failed', poll);
      expect(pollErrors, hasLength(1), reason: h.logs.join('\n'));
      expect(
        pollErrors.single,
        allOf(
          contains('errorCode=${AppErrorCode.networkUnavailable}'),
          contains('pollFailures=1'),
        ),
      );
      String? operationId(String line) =>
          RegExp(r'operationId=(\S+)').firstMatch(line)?.group(1);
      expect(operationId(pollErrors.single), isNotNull);
      expect(operationId(pollErrors.single), operationId(terminal.single));
      expect(
        lines('api.hermes_path.observed', poll).map(
          (line) => RegExp(r'pollFailures=(\d+)').firstMatch(line)?.group(1),
        ),
        ['2', '3', '4', '5'],
      );
      await h.noSecret();
    },
  );
  test(
    'server request timeout is unknown rather than a confirmed failure',
    () async {
      final h = _Harness(
        mailbox: (_, _, operation, _) async {
          if (operation == 'grant') {
            return {
              'type': 'boot_grant',
              'grant': '31' * 32,
              'candidate_token': '32' * 32,
            };
          }
          if (operation == 'server') {
            throw TimeoutException('private-capability');
          }
          return {'type': operation == 'reserve' ? 'reserved' : 'cancelled'};
        },
      );
      await h.controller.start();
      expect(
        (h.controller.state as ManualPairingTimedOut).code,
        AppErrorCode.providerTimeout,
      );
      h.failureLog(
        'timed_out',
        AppErrorCode.providerTimeout,
        'TimeoutException',
      );
      expect(
        h.logs.any((s) => s.contains('api.hermes_pairing.timed_out')),
        isTrue,
      );
      await h.noSecret();
    },
  );
  test(
    'untrusted receipt cannot pin and logs a verification failure',
    () async {
      final h = _Harness();
      final running = h.controller.start();
      await h.polled.future;
      h.poll.complete({'receipt': <String, dynamic>{}});
      await running;
      expect(h.stages, contains(ManualPairingVerifying));
      expect(h.controller.state, isA<ManualPairingFailed>());
      h.failureLog('failed', AppErrorCode.bootPairUsed, 'FormatException');
      expect(h.pins, 0);
      await h.noSecret();
    },
  );
  test(
    'cleanup failure logs and retry always generates a new operation',
    () async {
      final h = _Harness()
        ..reserveError = StateError('private-capability')
        ..cancelError = StateError('private-capability');
      await h.controller.start();
      h.failureLog(
        'retire_failed',
        AppErrorCode.operationInvalidState,
        'StateError',
      );
      final first = h.input!['setup'];
      h.reserveError = null;
      h.cancelError = null;
      final retry = h.controller.retry();
      await h.polled.future;
      expect(h.input!['setup']['operation_id'], isNot(first['operation_id']));
      expect(h.input!['setup']['pair_id'], isNot(first['pair_id']));
      await h.controller.cancel();
      h.poll.complete({'candidates': []});
      await retry;
      await h.noSecret();
    },
  );
  test('reservation deadline is bounded and logs unknown timeout', () async {
    final stalled = Completer<Map<String, dynamic>>();
    final h = _Harness(
      mailbox: (_, _, _, _) => stalled.future,
      deadline: const Duration(milliseconds: 30),
    );
    await h.controller.start();
    expect(
      (h.controller.state as ManualPairingTimedOut).code,
      AppErrorCode.providerTimeout,
    );
    h.failureLog('timed_out', AppErrorCode.providerTimeout, 'TimeoutException');
    stalled.complete({'type': 'cancelled'});
    await h.noSecret();
  });
}
