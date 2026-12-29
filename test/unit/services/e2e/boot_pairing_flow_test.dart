// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/application/boot_pairing_actions.dart';
import 'package:unboundchat/features/e2e/domain/boot_pairing_protocol.dart';
import 'package:unboundchat/features/e2e/data/e2e_relay_clock_provider.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/manual_pairing_clock.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../byoc/cloud_init_renderer_test.dart' show sample;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  const binding = 'gw-byoc-flow';
  var now = 1792584000000;
  SecureProtocolStore store({ProtocolRecord record = ProtocolRecord.state}) =>
      SecureProtocolStore(
        identity: const LocalDataIdentity.guest(),
        binding: binding,
        record: record,
        requireCurrent: () {},
      );
  BootPairingActions actions() => BootPairingActions(
    store: store(),
    keys: BindingKeys(store(record: ProtocolRecord.authority)),
    now: () => now,
  );
  Future<Map<String, dynamic>> prepare(BootPairingActions owner) =>
      owner.prepare(
        operationId: 'ab' * 16,
        url: 'wss://mailbox.example/e2e/v1',
        provider: 'hetzner',
      );
  for (final jump in [-3600000, 3600000]) {
    test(
      'cloud live validation follows elapsed time after wall jump $jump',
      () async {
        now = 1792584000000;
        final issued = now;
        var elapsed = const Duration(minutes: 2);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final owner = BootPairingActions(
          store: store(),
          keys: BindingKeys(store(record: ProtocolRecord.authority)),
          now: () => now,
          clock: ManualPairingClock(wallNow: () => now, elapsed: () => elapsed),
        );
        final input = await prepare(owner);
        now += jump;
        elapsed += const Duration(minutes: 29, seconds: 59);
        expect((await owner.pending())['state'], 'pending');
        expect((await prepare(owner))['setup'], input['setup']);
        expect(await owner.serverChallenge('42'), contains('signature'));
        // Signed poll freshness is still in the relay/wall time domain.
        expect((await owner.pollProof())['expires'], now + 30000);
        expect(input['setup']['issued'], issued);
        elapsed += const Duration(seconds: 1);
        await expectLater(
          owner.pending(),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'code',
              'pair_expired',
            ),
          ),
        );
        final saved = (await store().readSnapshot())['boot'];
        expect(saved['state'], 'expired');
        expect(saved.containsKey('secret'), isFalse);
        expect(logs.join(), contains('operation=boot_cleanup'));
        expect(logs.join(), contains('state=expired'));
        expect(logs.join(), isNot(contains(input['secret'])));
      },
    );
  }
  for (final jump in [-3600000, 3600000]) {
    test('cloud verifies a sealed candidate after wall jump $jump', () async {
      now = 1792584000000;
      final issued = now;
      var elapsed = Duration.zero;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final owner = BootPairingActions(
        store: store(),
        keys: BindingKeys(store(record: ProtocolRecord.authority)),
        now: () => now,
        clock: ManualPairingClock(wallNow: () => now, elapsed: () => elapsed),
      );
      final input = await prepare(owner);
      final setup = protocolMap(input['setup']);
      final connectorKeys = BindingKeys(
        SecureProtocolStore(
          identity: const LocalDataIdentity.guest(),
          binding: 'gw-cloud-clock-connector',
          record: ProtocolRecord.authority,
          requireCurrent: () {},
        ),
      );
      final connector = await connectorKeys.create();
      final transcript = {
        'setup': setup,
        'server_id': '42',
        'connector': connector,
        'connector_nonce': '34' * 32,
      };
      elapsed = const Duration(minutes: 25);
      final peerNow = issued + elapsed.inMilliseconds;
      final derived = await bootProofs(
        transcript,
        unhex(input['secret']),
        peerNow,
      );
      final proof = {
        'transcript': transcript,
        'connector_proof': derived['connector_proof'],
        'connector_signature': hex(
          (await connectorKeys.sign([
            ...domain('boot-transcript'),
            ...canonical(transcript),
          ])).bytes,
        ),
      };
      Future<Map<String, dynamic>> announce(Map<String, dynamic> body) =>
          buildEnvelope(
            {
              'v': 1,
              'mode': 'e2e_v1',
              'binding': binding,
              'epoch': 1,
              'sender': connector['id'],
              'seq': 1,
              'id': hex(randomBytes(16)),
              'time': peerNow,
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
            {'kind': 'boot_pairing_v1', 'operation': 'announce', 'body': body},
            {'body': bootListBody(transcript)},
            connectorKeys.sign,
          );
      final envelope = await announce(proof);
      now += jump;
      final bad = await announce({...proof, 'connector_signature': '00' * 64});
      await expectLater(
        owner.select(bad, '42'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'code',
            'candidate_rejected',
          ),
        ),
      );
      expect((await owner.pending())['selected'], isNull);
      expect(logs.join(), contains('errorCode=boot_candidate_rejected'));
      final selection = await owner.select(envelope, '42');
      final commitEnvelope = protocolMap(selection['envelope']);
      expect(commitEnvelope['header']['time'], now);
      final commit = protocolMap(
        await openEnvelope(
          commitEnvelope,
          connector['id'],
          await connectorKeys.recipient(),
          {'body': bootListBody(transcript)},
        ),
      );
      await verifyBootCommit(
        protocolMap(commit['body']),
        unhex(input['secret']),
        peerNow,
      );
      await expectLater(
        verifyBootCommit(
          protocolMap(commit['body']),
          unhex(input['secret']),
          setup['expires'],
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'code',
            'pair_expired',
          ),
        ),
      );
      expect(await owner.select(envelope, '42'), selection);
      elapsed = const Duration(minutes: 30);
      await expectLater(owner.select(envelope, '42'), throwsFormatException);
      final expired = await owner.pending();
      expect(expired['state'], 'expired');
      expect(expired.containsKey('secret'), isFalse);
      expect(logs.join(), contains('errorCode=boot_pair_expired'));
      expect(logs.join(), isNot(contains(input['secret'])));
    });
  }
  for (final jump in [-3600000, 3600000]) {
    test(
      'default cloud clock survives jump $jump; restart rechecks wall epoch',
      () async {
        now = 1792584000000;
        final owner = actions();
        final input = await prepare(owner);
        now += jump;
        expect((await owner.pending())['setup'], input['setup']);
        // Process restart cannot renew the original capability or silently
        // accept a persisted setup issued in the future of the new wall epoch.
        await expectLater(
          actions().pending(),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'code',
              'pair_expired',
            ),
          ),
        );
      },
    );
  }
  for (final offset in [-20000, 20000]) {
    test(
      'boot poll accepts phone skew $offset without a relay sample',
      () async {
        const relayNow = 1792584000000;
        now = relayNow + offset;
        final owner = actions();
        await prepare(owner);
        final proof = await owner.pollProof();
        final expires = proof['expires'] as int;
        // Exact relay/src/mailbox/boot-pairing.ts poll check, line 112.
        expect(expires > relayNow && expires <= relayNow + 60000, isTrue);
        expect(expires - now, 30000);
      },
    );
  }
  for (final offset in [-20000, 20000]) {
    test('relay clock drives boot poll and failure offset $offset', () async {
      const relayNow = 1792584000000;
      now = relayNow + offset;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final owner = BootPairingActions(
        store: store(),
        keys: BindingKeys(store(record: ProtocolRecord.authority)),
        now: () => now,
        relayNow: (_) => relayNow,
      );
      await prepare(owner);
      final proof = await owner.pollProof();
      final expires = proof['expires'] as int;
      // Exact relay/src/mailbox/boot-pairing.ts poll check, line 112.
      expect(expires > relayNow && expires <= relayNow + 60000, isTrue);
      expect(expires, relayNow + 30000);
      final request = diagnoseBootPolls((url, binding, operation, body) async {
        throw const ByocException(ByocFailure.unknown, httpStatus: 401);
      }, (_) => owner);
      await expectLater(
        request('wss://mailbox.example/e2e/v1', binding, 'poll', proof),
        throwsA(isA<ByocException>()),
      );
      final failure = logs.singleWhere(
        (line) => line.contains('operation=boot_poll'),
      );
      expect(failure, contains('clockOffsetSeconds=${-offset ~/ 1000}'));
      expect(failure, contains('proofValiditySeconds=30'));
      expect(failure, contains('errorRuntimeType='));
      expect(failure, contains('errorCode='));
      expect(failure, isNot(contains(proof['signature'])));
      now += 120000; // Phone wall-clock jumps cannot shift relay proofs.
      expect((await owner.pollProof())['expires'], expires);
    });
  }
  test(
    'relay samples follow monotonic time and stay isolated by origin',
    () async {
      final clock = E2eRelayClock();
      expect(clock.now('wss://mailbox.example/e2e/v1'), isNull);
      clock.record('wss://mailbox.example/e2e/v1', 1792584000000);
      final first = clock.now('wss://mailbox.example/e2e/v1')!;
      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(clock.now('wss://mailbox.example/other'), greaterThan(first));
      expect(clock.now('wss://other.example/e2e/v1'), isNull);
    },
  );
  test(
    'Dart phone and real connector exchange sealed boot proof, owner commit and receipt',
    () async {
      now = 1792584000000;
      final owner = actions(), input = await prepare(actions());
      expect(input['setup']['expires'] - input['setup']['issued'], 1800000);
      now += 25 * 60000;
      final directory = await Directory(
        'build/p9-checks',
      ).create(recursive: true);
      final run = await directory.createTemp('cross-stack-');
      addTearDown(() => run.delete(recursive: true));
      final server = await owner.serverChallenge('42');
      Future<Map<String, dynamic>> bridge({
        Map<String, dynamic>? commit,
        String? directoryPath,
        String? junk,
      }) async {
        final child = await Process.start('bun', [
          'connector/test/boot-pairing-bridge.ts',
        ]);
        final output = utf8.decoder.bind(child.stdout).join();
        final errors = utf8.decoder.bind(child.stderr).join();
        child.stdin.write(
          jsonEncode({
            'directory': directoryPath ?? run.path,
            'input': input,
            'server': server,
            'now': now,
            'commit': ?commit,
            'junk': ?junk,
          }),
        );
        await child.stdin.close();
        expect(await child.exitCode, 0, reason: await errors);
        final text = await output;
        expect(text, isNot(contains(input['secret'])));
        return protocolMap(jsonDecode(text));
      }

      final announced = await bridge();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      for (final kind in ['wrap', 'ciphertext', 'shape', 'proof']) {
        final junk = await bridge(junk: kind);
        await expectLater(
          owner.select(protocolMap(junk['envelope']), '42'),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'code',
              'candidate_rejected',
            ),
          ),
        );
        expect((await owner.pending())['selected'], isNull);
      }
      expect(
        lines.where(
          (line) =>
              line.contains('event=api.provider.failed') &&
              line.contains('operation=boot_select') &&
              line.contains('reason=candidate_rejected') &&
              line.contains('errorRuntimeType=FormatException') &&
              line.contains('errorCode=boot_candidate_rejected'),
        ),
        hasLength(4),
      );
      expect(lines.join('\n'), isNot(contains(input['secret'])));
      final selection = await owner.select(
        protocolMap(announced['envelope']),
        '42',
      );
      final cloneDir = await run.createTemp('clone-');
      final clone = await bridge(directoryPath: cloneDir.path);
      await expectLater(
        owner.select(protocolMap(clone['envelope']), '42'),
        throwsA(
          isA<FormatException>().having((e) => e.message, 'code', 'pair_used'),
        ),
      );

      // Reopen both owners: the original choice and exact commit survive.
      final reopened = actions();
      expect(
        await reopened.select(protocolMap(announced['envelope']), '42'),
        selection,
      );
      final result = await bridge(commit: protocolMap(selection['envelope']));
      await reopened.finish(protocolMap(result['envelope']));
      final paired = await reopened.pending();
      expect(paired['state'], 'paired');
      expect(paired.containsKey('secret'), isFalse);
      expect((await store().readSnapshot())['mode'], 'e2e_v1');
      now += 31 * 60000;
      await actions().finish(protocolMap(result['envelope']));
      expect((await actions().pending())['state'], 'paired');
    },
  );
  test(
    'expiry and cancellation erase the secret; failures have a safe log',
    () async {
      now = 1792584000000;
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final owner = actions(), input = await prepare(actions());
      await owner.retire();
      await expectLater(
        owner.select(<String, dynamic>{}, '42'),
        throwsFormatException,
      );
      expect(
        (await store().readSnapshot())['boot'].containsKey('secret'),
        isFalse,
      );
      expect(
        lines.any(
          (line) => line.contains('boot_select') && line.contains('failed'),
        ),
        isTrue,
      );
      expect(lines.join('\n'), isNot(contains(input['secret'])));
    },
  );
  test(
    'restart cleanup erases an expired secret and logs the expiry',
    () async {
      now = 1792584000000;
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await prepare(actions());
      now += 31 * 60000;
      await expectLater(
        actions().pending(),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'code',
            'pair_expired',
          ),
        ),
      );
      final pending = (await store().readSnapshot())['boot'];
      expect(pending['state'], 'expired');
      expect(pending.containsKey('secret'), isFalse);
      expect(
        lines.any(
          (line) => line.contains('boot_cleanup') && line.contains('expired'),
        ),
        isTrue,
      );
    },
  );
  test(
    'failed preflight erases its boot secret before any cloud purchase',
    () async {
      now = 1792584000000;
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final owner = actions();
      var requests = 0;
      final coordinator = BootPairingCoordinator(
        ownerForPlan: (_) => owner,
        mailbox: (url, binding, operation, body) async {
          requests++;
          return {};
        },
        onPaired: (_, _) async => fail('Unexpected pairing'),
      );
      final plan = ProvisioningPlan(
        operationId: 'ab' * 16,
        provider: ByocProvider.hetzner,
        location: 'fsn1',
        serverType: 'cx23',
        image: 'ubuntu-24.04',
      );
      await expectLater(
        coordinator.bootstrap(
          plan,
          sample(),
          'wss://mailbox.example/e2e/v1',
          32768,
        ),
        throwsA(isA<ByocException>()),
      );
      expect(requests, 0);
      final pending = (await store().readSnapshot())['boot'];
      expect(pending['state'], 'cancelled');
      expect(pending.containsKey('secret'), isFalse);
      expect(
        lines.any(
          (line) =>
              line.contains('boot_bootstrap') &&
              line.contains('failed') &&
              line.contains('byoc_bootstrap_profile_invalid'),
        ),
        isTrue,
      );
    },
  );
}
