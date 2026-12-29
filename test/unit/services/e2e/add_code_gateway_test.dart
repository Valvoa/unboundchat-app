// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/services/e2e/add_code_diagnostics.dart';
import 'package:unboundchat/services/e2e/add_code_owner.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/mailbox_delivery_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final expired in [false, true]) {
    test(
      '${expired ? 'expiry' : 'cancel'} then reachability probe still allows a fresh gateway offer',
      () async {
        FlutterSecureStorage.setMockInitialValues({});
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        final process = await Process.start('bun', [
          'run',
          'connector/test/e2e-layer/trusted-add-code-gateway-bridge.ts',
        ]);
        final lines = StreamIterator(
          process.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter()),
        );
        final stderr = process.stderr.drain<void>();
        Future<Map<String, dynamic>> call(
          String operation,
          Map<String, dynamic> body,
        ) async {
          process.stdin.writeln(
            jsonEncode({'operation': operation, 'body': body}),
          );
          if (!await lines.moveNext()) throw StateError('bridge_closed');
          final response = protocolMap(jsonDecode(lines.current));
          if (response['error'] != null) {
            throw FormatException(response['error']);
          }
          return protocolMap(response['result']);
        }

        AddCodeOwner? owner;
        HermesE2eGateway? gateway;
        try {
          final initial = await call('init', {});
          int now = initial['now'];
          SecureProtocolStore store(ProtocolRecord record) =>
              SecureProtocolStore(
                identity: const LocalDataIdentity.guest(),
                binding: initial['binding'],
                record: record,
                requireCurrent: () {},
              );
          final state = store(ProtocolRecord.state),
              keys = BindingKeys(store(ProtocolRecord.authority));
          await keys.store.transaction(
            (s) async => s.addAll(protocolMap(initial['authority'])),
          );
          await state.transaction((s) async {
            await pinDeviceList(
              s,
              protocolMap(initial['list']),
              initial['list']['body']['owner_key'],
            );
            s['mailbox'] = {
              'url': 'wss://mail.test/e2e/v1',
              'routing': 'hosted',
            };
            s['appScope'] = initial['scope'];
          });
          final protocol = ProtocolClient(
            store: state,
            keys: keys,
            endpoint: (await keys.publicDevice())['id'],
            recipientKey: await keys.recipient(),
            sign: keys.sign,
            validatePayload: (p, sender) => validateHermesE2ePayload(
              p,
              sender: sender,
              endpoint: initial['authority']['endpoint'],
              connector: initial['list']['body']['connector']['id'],
              binding: initial['binding'],
            ),
          );
          final mailbox = _Mailbox(call);
          final actor = HermesE2eGateway(
            transport: HermesE2eTransport(protocol: protocol, mailbox: mailbox),
            mailbox: mailbox,
            apply: (_) async => null,
            requireCurrent: () {},
          );
          gateway = actor;
          await actor.request('protocol', {
            'maxVersion': 3,
            'accept': ['trusted_add_code_v1_r6'],
          });
          expect(mailbox.sent.take(2), ['publish', 'fetch']);
          owner = AddCodeOwner(
            store: state,
            keys: keys,
            journal: store(ProtocolRecord.addCodeRejection),
            port: _OwnerPort(actor),
            origin: 'https://mail.test',
            automatic: false,
            now: () => now,
          );
          await owner.start();
          expect(owner.view.phase, AddCodePhase.showingCode);
          final oldCode = owner.view.code;
          if (expired) {
            now = (await call('advance', {'ms': 600000}))['now'];
            await owner.check();
          } else {
            await owner.reject(mismatch: false);
          }
          expect(owner.view.phase, AddCodePhase.cancelled);
          expect(owner.view.code, isEmpty);
          // This is the production reachability probe's accept list omission.
          await actor.request('protocol', {
            'maxVersion': 3,
            'accept': ['agent_profile_v1'],
          });
          await owner.newCode();
          expect(owner.view.phase, AddCodePhase.showingCode);
          expect(owner.view.code, isNot(oldCode));
          expect(
            (await call('inspect', {}))['pairs'],
            unorderedEquals([
              {'state': expired ? 'expired' : 'cancelled'},
              {'state': 'offered'},
            ]),
          );
          // Genuine missing support remains a known refusal, not a broken reader.
          await owner.reject(mismatch: false);
          await call('disable', {});
          await owner.newCode();
          expect(owner.view.phase, AddCodePhase.unavailable);
          await actor.poll();
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.add_code.degraded'),
                contains('errorCode=e2e_code_upgrade'),
              ),
            ),
          );
          expect(logs.join(), contains('connectorCode=upgrade_required'));
          expect(mailbox.erasedThrough, isNotEmpty);
          expect(
            logs,
            contains(
              allOf(contains('stage=mailbox_erase'), contains('state=ok')),
            ),
          );
          await actor.close();
          await owner.check();
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.add_code.degraded'),
                contains('errorRuntimeType=FormatException'),
                contains('reason=mailbox_unavailable'),
                contains('errorCode=e2e_code_closed'),
              ),
            ),
          );
          expect(logs.join(), isNot(contains(oldCode)));
        } finally {
          await owner?.close();
          await gateway?.close();
          await process.stdin.close();
          await lines.cancel();
          expect(await process.exitCode, 0);
          await stderr;
          AppLogger.instance.clearSessionSink();
        }
      },
    );
  }

  test(
    'closed add-code mailbox has a stable diagnostic code without content',
    () {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      addCodeEvent(
        AddCodeOperation.offer,
        'unavailable',
        error: const FormatException('mailbox_unavailable'),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=api.add_code.degraded'),
            contains('reason=mailbox_unavailable'),
            contains('errorCode=e2e_code_closed'),
          ),
        ),
      );
    },
  );
}

class _OwnerPort implements AddCodeOwnerPort {
  _OwnerPort(this.gateway);
  final HermesE2eGateway gateway;
  @override
  Future<E2eAddAuthority> authority() async => E2eAddAuthority.allowed;
  @override
  Future<Map<String, dynamic>> offer(Map<String, dynamic> request) => gateway
      .pairOffer(request['request']['clientActionId'], codeRequest: request);
  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> body,
  ) => gateway.request(operation, body);
  @override
  Future<Map<String, dynamic>> frame(Map<String, dynamic> frame) =>
      gateway.addCodeFrame(frame);
  @override
  Future<E2eDeviceChange> continueMembership(
    String pairId,
    Map<String, dynamic> device,
    Future<void> Function() authorize,
  ) => throw StateError('not_used');
}

class _Mailbox implements HermesMailboxSession {
  _Mailbox(this.call);
  final Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
  call;
  final frames = <Map<String, dynamic>>[];
  final sent = <String>[];
  final delivery = MailboxDeliveryFixture();
  Map<String, int> get erasedThrough => delivery.erasedThrough;
  Future<void>? pending;
  @override
  Future<void> publish(List<int> wire) async {
    sent.add('publish');
    await call('publish', {'envelope': parseCanonical(wire)});
  }

  @override
  void send(Map<String, dynamic> frame) {
    sent.add(frame['type'] as String);
    pending = () async {
      if (frame['type'] == 'fetch') {
        final response = await call('fetch', frame);
        frames.addAll((response['frames'] as List).map(protocolMap));
        frames.add(delivery.batch(frame, protocolMap(response['batch'])));
      } else if (frame['type'] == 'erase') {
        // The bridge hosts rendezvous, not recipient delivery storage.
        frames.add(delivery.erase(frame));
      } else {
        frames.add(await call('frame', frame));
      }
    }();
  }

  @override
  Future<Map<String, dynamic>> next() async {
    await pending;
    return frames.removeAt(0);
  }

  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => throw StateError('not_used');
  @override
  Future<void> close() async {}
}
