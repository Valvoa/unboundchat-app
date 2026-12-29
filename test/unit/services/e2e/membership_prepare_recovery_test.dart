// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_device_port.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_devices.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../support/add_code_app_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final loseReply in [false, true]) {
    test(
      'interrupted prepare reconciles before a fresh offer: lost=$loseReply',
      () async {
        final h = AddCodeAppHarness();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await h.init();
        addTearDown(h.close);
        await h.comparing();
        await h.confirmB();
        final original = h.devices;
        var interrupted = false;
        h.devices = HermesE2eDevices(
          store: h.ownerStore,
          keys: h.ownerKeys,
          gateway: () async => _Port((operation, body) async {
            final reply = await h.request(operation, body);
            if (operation == 'membership_prepare' && !interrupted) {
              interrupted = true;
              await h.advance(600001);
              if (loseReply) throw const FormatException('mailbox_unavailable');
            }
            return reply;
          }),
          commitAndReconnect: (_) async =>
              fail('expired prepare cannot commit'),
        );
        await h.a.match();
        expect(interrupted, isTrue);
        final pending = (await h.ownerStore.readSnapshot())['deviceChange'];
        expect(pending, isNotNull);
        if (!loseReply) expect(pending['planId'], isNotNull);
        expect(pending['candidate'], isNull);
        expect((await h.ownerKeys.store.readSnapshot())['staged'], isNull);
        await h.a.check();
        expect(h.a.view.outcome, AddCodeOutcome.refused);
        // A new manager models restart between signed terminal observation and
        // intent cleanup. Authority must reconcile even without survivor rows.
        h.devices = original;
        expect(await h.devices.authority(), E2eAddAuthority.allowed);
        expect((await h.ownerStore.readSnapshot())['deviceChange'], isNull);
        final retired = <String, dynamic>{...pending};
        await h.ownerStore.transaction((s) async {
          s['deviceChange'] = {...retired, 'pairId': 'ff' * 16};
        });
        expect(await h.devices.authority(), E2eAddAuthority.busy);
        expect(
          (await h.ownerStore.readSnapshot())['deviceChange']['pairId'],
          'ff' * 16,
        );
        await h.ownerStore.transaction((s) async => s.remove('deviceChange'));
        await h.a.newCode();
        expect(h.a.view.phase, AddCodePhase.showingCode);
        expect(
          logs.join(),
          contains(
            loseReply
                ? 'state=membership_intent_retired'
                : 'state=terminal_settled',
          ),
        );
      },
    );
  }
}

class _Port implements HermesE2eDevicePort {
  _Port(this.send);
  final Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
  send;
  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) => send(operation, body);
  @override
  Future<Map<String, dynamic>> pairOffer(
    String actionId, {
    Map<String, dynamic>? codeRequest,
  }) async => throw StateError('No offer expected');
}
