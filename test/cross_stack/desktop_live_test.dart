// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/desktop_takeover/domain/desktop_viewer.dart';
import 'package:unboundchat/services/e2e/desktop_stream/desktop_session.dart';
import 'package:unboundchat/services/e2e/desktop_stream/mailbox_desktop_live_port.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/desktop_stream/desktop_mailbox_socket.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import '../unit/services/e2e/cross_stack/live_app.dart';

class _Guard implements DesktopCaptureGuard {
  @override
  Future<bool> protect() async => true;
  @override
  Future<void> release() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final input = Platform.environment['E2EWIRE_DESKTOP_INPUTS'];
  test(
    'stock display -> connector -> volatile hosted mailbox -> Dart viewer',
    () async {
      final inputs = protocolMap(jsonDecode(File(input!).readAsStringSync()));
      final oldHttp = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = oldHttp);
      installFileStorage(inputs['root'] as String);
      SecurityContext.defaultContext.setTrustedCertificates(
        '${inputs['root']}/tls.crt',
      );
      final app = LiveApp(inputs);
      addTearDown(app.close);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await app.pair();
      app.client = ProtocolClient(
        store: app.store,
        endpoint: app.device['id'] as String,
        keys: app.keys,
        recipientKey: app.recipient,
        sign: app.sign,
        validatePayload: (payload, sender) => validateHermesE2ePayload(
          payload,
          sender: sender,
          endpoint: app.device['id'] as String,
          connector: app.list['body']['connector']['id'] as String,
          binding: app.store.binding,
        ),
      );
      await app.connect();
      await app.wait((m) => m['operation'] == 'device_scope');
      expect((await app.control('/desktop'))['ready'], isTrue);
      final snapshot = await app.store.readSnapshot();
      final mailbox = await DesktopMailboxSocket.connect(
        url: '${inputs['relay'].replaceFirst('https:', 'wss:')}/e2e/v1',
        binding: app.store.binding,
        endpoint: app.device['id'] as String,
        sign: app.keys.sign,
        epoch: app.list['body']['epoch'] as int,
        routing: 'embedded',
      );
      var biometricCalls = 0;
      final port = MailboxDesktopLivePort(
        mailbox: mailbox,
        store: app.store,
        keys: app.keys,
        phone: app.recipient,
        pinned: {
          ...app.list,
          'hash': snapshot['listHash'],
          'phone': app.device,
        },
        requireCurrent: () {},
        authenticate: () async {
          biometricCalls++;
          return true;
        },
      );
      addTearDown(port.close);
      await port.start();
      final target = await port.currentHelp();
      expect(target, isNotNull);
      final session = DesktopSession(
        target: target!,
        port: port,
        phone: app.recipient,
        sign: (bytes) async => (await app.keys.sign(bytes)).bytes,
        captureGuard: _Guard(),
        isUnlocked: () => true,
      );
      addTearDown(session.dispose);
      final deniedGeneration = await port.reserveGeneration(target.binding);
      await expectLater(
        port.request(
          target: DesktopHelpTarget(target.binding, 'unknown-help'),
          generation: deniedGeneration,
          control: false,
          previousStream: null,
        ),
        throwsStateError,
      );
      expect(logs.join(), contains('reason=desktop_help_unavailable'));
      await session.open();
      expect(session.state, DesktopViewerState.watch);
      final painted = <int>[];
      final watchRead = session.receive((bytes) async {
        painted.addAll(bytes);
      });
      final until = DateTime.now().add(const Duration(seconds: 10));
      while (painted.length < 62) {
        if (DateTime.now().isAfter(until)) {
          throw StateError('watch_frame_unknown');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(utf8.decode(painted.take(12).toList()), 'RFB 003.008\n');
      expect(painted.sublist(58, 62), unhex('3399cc00'));
      await Future<void>.delayed(const Duration(seconds: 31));
      expect(session.state, DesktopViewerState.watch);
      stdout.writeln('E2EWIRE_DESKTOP PASS idle Watch stays live');
      final handshake = [...utf8.encode('RFB 003.008\n'), 1, 1];
      final key = unhex('0401000000000041');
      await session.send(Uint8List.fromList([...handshake, ...key]));
      await session.takeOver(confirmed: false);
      expect(session.state, DesktopViewerState.watch);
      expect(biometricCalls, 0);
      expect((await app.control('/stock'))['keyEvents'], 0);
      final nativeApproval = port.authenticate;
      port.authenticate = () async => false;
      await expectLater(
        port.request(
          target: target,
          generation: await port.reserveGeneration(target.binding),
          control: true,
          previousStream: port.recovery(target)!.streamId,
        ),
        throwsStateError,
      );
      port.authenticate = () async {
        throw StateError('private_biometric_detail');
      };
      await expectLater(
        port.request(
          target: target,
          generation: await port.reserveGeneration(target.binding),
          control: true,
          previousStream: port.recovery(target)!.streamId,
        ),
        throwsStateError,
      );
      expect(logs.join(), contains('reason=desktop_biometric_unavailable'));
      expect(logs.join(), isNot(contains('private_biometric_detail')));
      expect((await app.control('/stock'))['holder'], 'agent');
      port.authenticate = nativeApproval;
      await session.takeOver(confirmed: true);
      expect(session.state, DesktopViewerState.control);
      expect(biometricCalls, 1);
      await watchRead;
      await Future<void>.delayed(const Duration(milliseconds: 350));
      await session.send(Uint8List.fromList([...handshake, ...key]));
      final inputDeadline = DateTime.now().add(const Duration(seconds: 5));
      while ((await app.control('/stock'))['keyEvents'] != 1) {
        if (DateTime.now().isAfter(inputDeadline)) {
          throw StateError('bridge_input_unknown');
        }
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect((await app.control('/stock'))['holder'], 'human');
      expect((await app.control('/renew-desktop'))['renewed'], isTrue);
      expect((await app.control('/stock'))['holder'], 'human');
      stdout.writeln('E2EWIRE_DESKTOP PASS renewal keeps human lease');
      await app.control('/next-help');
      final nextTarget = await port.currentHelp();
      expect(nextTarget, isNot(target));
      session.close();
      final nextSession = DesktopSession(
        target: nextTarget!,
        port: port,
        phone: app.recipient,
        sign: (bytes) async => (await app.keys.sign(bytes)).bytes,
        captureGuard: _Guard(),
        isUnlocked: () => true,
      );
      addTearDown(nextSession.dispose);
      await nextSession.open();
      expect(nextSession.state, DesktopViewerState.watch);
      expect(nextSession.canHandBack, isTrue);
      expect((await app.control('/stock'))['holder'], 'human');
      await nextSession.handBack();
      expect(nextSession.state, DesktopViewerState.disconnected);
      expect((await app.control('/stock'))['holder'], 'agent');
      expect(logs.join(), contains('operation=takeover'));
      expect(logs.join(), contains('operation=release'));
      expect(logs.join(), isNot(contains('RFB 003.008')));
      stdout.writeln(
        'E2EWIRE_DESKTOP PASS: Watch frames, confirmation, fresh proof, bridge input, Hand back',
      );
    },
    skip: input == null,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
