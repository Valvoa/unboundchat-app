// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/async/bounded.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_device_port.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_devices.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'concurrent owner removals combine only the two authorized offline targets',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final fixture = protocolMap(
        jsonDecode(
          File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
        ),
      );
      final list = protocolMap(fixture['list']);
      const identity = LocalDataIdentity.guest();
      final state = SecureProtocolStore(
        identity: identity,
        binding: 'gw-vector',
        requireCurrent: () {},
      );
      final keys = BindingKeys(state.related(ProtocolRecord.authority));
      final owner = list['body']['devices'][0];
      await keys.store.transaction(
        (s) async => s.addAll({
          'signing': base64Encode(
            unhex(fixture['keys']['devices'][0]['sign_seed']),
          ),
          'encryption': base64Encode(
            unhex(fixture['keys']['devices'][0]['enc_seed']),
          ),
          'ownerSeed': base64Encode(unhex(fixture['keys']['owner_seed'])),
          'endpoint': owner['id'],
          'keyId': owner['key_id'],
          'admin': true,
        }),
      );
      await state.transaction(
        (s) => pinDeviceList(s, list, list['body']['owner_key']),
      );
      final port = await _Bridge.open();
      addTearDown(port.close);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var commits = 0;
      HermesE2eDevices manager() => HermesE2eDevices(
        store: state,
        keys: keys,
        gateway: () async => port,
        revokeDeadline: const Duration(seconds: 3),
        commitAndReconnect: (body) async {
          commits++;
          final result = await port.request('membership_commit', body);
          await state.transaction((s) async {
            await pinDeviceList(s, protocolMap(result['list']), s['owner']);
            s['membershipConfirmed'] = s['listHash'];
            s.remove('deviceChange');
          });
          await keys.activate(
            protocolMap(result['list']),
            list['body']['owner_key'],
          );
        },
      );
      final firstTarget = list['body']['devices'][1]['id'] as String;
      final secondTarget = list['body']['devices'][2]['id'] as String;
      final first = manager().revoke(firstTarget);
      await port.firstProposal.future;
      final second = manager().revoke(secondTarget);
      // Hold the connector's first ready reply until the competing request has
      // persisted its target alongside the first one in the intent reservation.
      final wait = Stopwatch()..start();
      while (true) {
        final snapshot = await state.readSnapshot();
        final removals = snapshot['deviceChange']?['remove'] as List?;
        if (removals != null &&
            removals.contains(firstTarget) &&
            removals.contains(secondTarget)) {
          break;
        }
        if (wait.elapsed >= const Duration(seconds: 10)) {
          fail('Timed out waiting for both revocation targets to be reserved');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      port.release.complete();
      expect(
        await Future.wait([first, second]),
        everyElement(E2eDeviceChange.applied),
      );
      expect(commits, 1);
      expect(port.removals.last.toSet(), {
        list['body']['devices'][1]['id'],
        list['body']['devices'][2]['id'],
      });
      expect(port.cancellations, 1);
      final settled = await state.readSnapshot();
      expect(settled['list']['body']['devices'], hasLength(1));
      expect(settled['membershipConfirmed'], settled['listHash']);
      expect(logs.join(), contains('reason=revision_conflict'));
    },
  );
}

class _Bridge implements HermesE2eDevicePort {
  _Bridge(this.process);
  final Process process;
  final pending = <int, Completer<Map<String, dynamic>>>{};
  final firstProposal = Completer<void>(), release = Completer<void>();
  final removals = <List<String>>[];
  var sequence = 0, cancellations = 0;
  static Future<_Bridge> open() async {
    final bridge = _Bridge(
      await Process.start('bun', [
        'connector/test/membership-revocation-bridge.ts',
      ]),
    );
    final ready = Completer<void>();
    bridge.process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            final row = protocolMap(jsonDecode(line));
            if (row['ready'] == true && row['id'] == null) {
              ready.complete();
              return;
            }
            final next = bridge.pending.remove(row['id']);
            if (row['error'] != null) {
              next!.completeError(
                HermesE2eRemoteRefusal(
                  row['error'],
                  operation: 'membership_prepare',
                  requestId: hex(randomBytes(16)),
                ),
              );
            } else {
              next!.complete(protocolMap(row['result']));
            }
          },
          onDone: () {
            if (!ready.isCompleted) {
              ready.completeError(
                StateError(
                  'Membership revocation bridge closed stdout before reporting ready',
                ),
              );
            }
          },
        );
    unawaited(bridge.process.stderr.drain<void>());
    // Report a bridge startup failure before the test runner's 30 s timeout.
    const startupDeadline = Duration(seconds: 20);
    try {
      await bounded(
        ready.future,
        within: startupDeadline,
        onTimeout: LogEvents.performanceBoundedOperationTimedOut,
      );
    } catch (error) {
      bridge.process.kill();
      if (error is TimeoutException) {
        throw TimeoutException(
          'Timed out waiting for the membership revocation bridge to report ready',
          startupDeadline,
        );
      }
      rethrow;
    }
    return bridge;
  }

  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) async {
    if (operation == 'membership_prepare') {
      removals.add(List<String>.from(body['remove'] as List));
    }
    if (operation == 'membership_cancel') cancellations++;
    final id = ++sequence, result = Completer<Map<String, dynamic>>();
    pending[id] = result;
    process.stdin.writeln(
      jsonEncode({'id': id, 'operation': operation, 'body': body}),
    );
    final reply = await result.future;
    if (operation == 'key_proposal' && !firstProposal.isCompleted) {
      firstProposal.complete();
      await release.future;
    }
    return reply;
  }

  @override
  Future<Map<String, dynamic>> pairOffer(
    String actionId, {
    Map<String, dynamic>? codeRequest,
  }) async => throw StateError('No pairing');
  Future<void> close() async {
    await process.stdin.close();
    await process.exitCode;
  }
}
