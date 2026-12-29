// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

import 'live_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // This opt-in test must use real loopback sockets, rather than Flutter's
  // widget-test HTTP stub. LiveApp separately refuses external HTTP hosts.
  HttpOverrides.global = null;
  final inputPath = Platform.environment['CROSS_STACK_INPUTS'];
  test(
    'stock Hermes + hosted mailbox + production Dart protocol client',
    () async {
      final inputs = protocolMap(
        jsonDecode(File(inputPath!).readAsStringSync()),
      );
      installFileStorage(inputs['root'] as String);
      final app = LiveApp(inputs);
      addTearDown(app.close);
      await app.pair();
      final initial = await app.snapshot();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await app.connect();
      final originals = await deadline(() async {
        for (;;) {
          final rows = await app.fetchRaw(after: 0);
          if (rows.length >= 3) return rows;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }());

      Future<void> rejected(
        Future<Object?> Function() operation,
        String code,
      ) async {
        final before = jsonEncode(await app.snapshot());
        await expectLater(
          operation(),
          throwsA(
            isA<FormatException>().having((e) => e.message, 'code', code),
          ),
        );
        expect(
          jsonEncode(await app.snapshot()) == before,
          isTrue,
          reason: 'refusal must not commit state or ACK',
        );
      }

      Future<List<dynamic>> attacked(String name) async {
        await app.restore(initial);
        await app.connect(attack: name);
        return app.fetchRaw(after: 0);
      }

      // Each attack comes through the real WSS mutator at the relay boundary.
      for (final attack in ['key_swap', 'rollback', 'device_add']) {
        await app.restore(initial);
        await app.connect(attack: attack);
        final batch = await app.rpc({
          'type': 'lists',
          'after_epoch': 0,
          'limit': 32,
        });
        expect(batch['type'], 'list_batch');
        await rejected(
          () => app.client.installList(
            protocolMap(batch['lists'][0]),
            app.list['body']['owner_key'] as String,
          ),
          'list_rollback',
        );
        expect((await app.snapshot())['list']['body']['devices'].length, 1);
        stdout.writeln(
          'CROSS_STACK PASS M_${attack.toUpperCase()}: list_rollback; pins unchanged',
        );
      }
      var rows = await attacked('metadata');
      await rejected(
        () => app.client.receive(canonical(rows.first)),
        'invalid_signature',
      );
      stdout.writeln(
        'CROSS_STACK PASS M_METADATA: invalid_signature; no content or ACK',
      );
      rows = await attacked('downgrade');
      await rejected(
        () => app.client.receive(canonical(rows.first)),
        'downgrade_refused',
      );
      expect((await app.rpc({'type': 'legacy'}))['code'], 'downgrade_refused');
      app.client = app.makeClient();
      expect((await app.snapshot())['mode'], 'e2e_v1');
      stdout.writeln(
        'CROSS_STACK PASS M_DOWNGRADE: downgrade_refused; mode survives reopen',
      );
      rows = await attacked('reorder');
      await rejected(
        () => app.client.receive(canonical(rows.first)),
        'sequence_gap',
      );
      expect(await app.through, 0);
      stdout.writeln(
        'CROSS_STACK PASS M_REORDER: sequence_gap; prefix unchanged',
      );
      rows = await attacked('drop');
      expect(rows, isEmpty);
      expect(await app.through, 0);
      expect((await app.snapshot())['acked'], isNull);
      stdout.writeln(
        'CROSS_STACK PASS M_DROP: empty mailbox leaves delivery pending',
      );
      rows = await attacked('replay');
      expect(canonicalString(rows[0]) == canonicalString(rows[1]), isTrue);
      expect(await app.client.receive(canonical(rows[0])), isNotNull);
      final committed = jsonEncode(await app.snapshot());
      expect(await app.client.receive(canonical(rows[1])), isNull);
      expect(jsonEncode(await app.snapshot()) == committed, isTrue);
      // Earlier saved identities are refused after the prefix advances.
      await app.client.receive(canonical(rows[2]));
      await rejected(
        () => app.client.receive(canonical(rows[0])),
        'replay_rejected',
      );
      stdout.writeln(
        'CROSS_STACK PASS M_REPLAY: duplicate no-op; older replay_rejected',
      );

      await app.restore(initial);
      await app.connect();
      await app.fetch();
      expect(await app.through, greaterThanOrEqualTo(originals.length));
      final conversations = await app.wait(
        (m) => m['operation'] == 'conversations_result',
      );
      final channel = conversations['body']['conversations'][0]['channelId'];
      final conversationA = uuid(), conversationB = uuid();
      Map<String, dynamic> text(String conversation, String value) => {
        'type': 'send_text',
        'channelId': channel,
        'conversationId': conversation,
        'clientMessageId': uuid(),
        'text': value,
      };
      final first = text(conversationA, 'cross-stack-private-A');
      final accepted = await app.action(first);
      expect(accepted['operation'], 'actions_result');
      final replyA = await app.wait(
        (m) =>
            m['operation'] == 'event' &&
            m['body']['content'] == 'echo:cross-stack-private-A',
      );
      expect(replyA['body']['conversationId'], conversationA);
      expect(
        canonicalString((await app.action(first))['body']) ==
            canonicalString(accepted['body']),
        isTrue,
      );
      final second = text(conversationB, 'cross-stack-private-B');
      expect((await app.action(second))['operation'], 'actions_result');
      final replyB = await app.wait(
        (m) =>
            m['operation'] == 'event' &&
            m['body']['content'] == 'echo:cross-stack-private-B',
      );
      expect(replyB['body']['conversationId'], conversationB);
      expect(
        replyB['body']['conversationId'] != replyA['body']['conversationId'],
        isTrue,
      );
      stdout.writeln(
        'CROSS_STACK PASS HAPPY_TEXT: paired QR/SAS; new threads; isolated replies',
      );

      final questionAction = text(conversationA, 'question');
      await app.action(questionAction);
      final prompt = (await app.wait(
        (m) =>
            m['operation'] == 'event' &&
            m['body']['metadata']['contentKind'] == 'prompt' &&
            m['body']['metadata']['prompt']['state'] == 'open',
      ))['body'];
      final answer = <String, dynamic>{
        'type': 'answer_prompt',
        'channelId': channel,
        'conversationId': conversationA,
        'answerId': uuid(),
        'promptMessageId': prompt['messageId'],
        'promptId': prompt['metadata']['prompt']['promptId'],
        'optionId': 'c0',
        'promptVersion': prompt['metadata']['prompt']['promptVersion'],
      };
      expect(
        (await app.action({
          ...answer,
          'promptVersion': '00' * 32,
        }))['body']['code'],
        'prompt_outdated',
      );
      expect(
        (await app.action(answer))['body']['promptVersion'],
        answer['promptVersion'],
      );
      final beforeStale = (await app.control('/state'))['actions'].length;
      expect(
        (await app.action({...answer, 'answerId': uuid()}))['body']['code'],
        'prompt_outdated',
      );
      expect((await app.control('/state'))['actions'].length, beforeStale);
      stdout.writeln(
        'CROSS_STACK PASS M_STALE_APPROVAL: prompt_outdated; one answer; no stale dispatch',
      );

      final bytes = utf8.encode('cross-stack-private-file-canary');
      final manifest = <String, dynamic>{
        'v': 1,
        'binding': app.qr['binding'],
        'epoch': 1,
        'file_id': freshId(),
        'key': hex(randomBytes(32)),
        'nonce_prefix': hex(randomBytes(8)),
        'size': bytes.length,
        'chunk_size': 65536,
        'chunks': 1,
        'sha256': hex(await sha256(bytes)),
        'filename': 'private.txt',
        'mime': 'text/plain',
      };
      final mediaAction = freshId(), clientMessage = uuid();
      final intent = {
        'accountGeneration': app.scope!['deviceGeneration'],
        'gatewayGeneration': app.scope!['deviceGeneration'],
        'deviceId': app.scope!['deviceId'],
        'deviceGeneration': app.scope!['deviceGeneration'],
        'channelId': channel,
        'conversationId': conversationA,
        'clientMessageId': clientMessage,
        'direction': 'app_to_hermes',
        'mediaKind': 'document',
        'filename': manifest['filename'],
        'mime': manifest['mime'],
        'size': bytes.length,
        'declaredSha256': manifest['sha256'],
      };
      final offered = await app.send('media_intent', {
        'mediaActionId': mediaAction,
        'intent': intent,
        'manifest': manifest,
      });
      expect(
        (await app.wait(
          (m) => m['request_id'] == offered['request_id'],
        ))['operation'],
        'media_result',
      );
      expect(
        (await app.rpc({
          'type': 'blob_reserve',
          'file_id': manifest['file_id'],
          'chunks': 1,
          'recipients': [app.list['body']['connector']['id']],
        }))['type'],
        'blob_reserved',
      );
      await app.blob(
        'PUT',
        manifest,
        sealed: await mediaSeal(manifest, 0, bytes),
      );
      final status = await app.send('media_status', {
        'mediaActionId': mediaAction,
      });
      expect(
        (await app.wait(
          (m) => m['request_id'] == status['request_id'],
        ))['body']['state'],
        'ready',
      );
      expect(
        (await app.action({
          'type': 'send_media',
          'channelId': channel,
          'conversationId': conversationA,
          'clientMessageId': clientMessage,
          'mediaActionId': mediaAction,
          'mediaId': manifest['file_id'],
          'mediaKind': 'document',
          'caption': 'file',
        }))['operation'],
        'actions_result',
      );
      final media = (await app.wait(
        (m) => m['operation'] == 'event' && m['body']['content'] == 'file-echo',
      ))['body'];
      final download = protocolMap(
        (await app.wait(
          (m) =>
              m['operation'] == 'media_manifest' &&
              m['body']['eventId'] == media['eventId'],
        ))['body']['manifest'],
      );
      final sealed = await app.blob('GET', download);
      expect(
        hex(
              await sha256(
                (await VerifiedMedia.open(download, [sealed])).bytes,
              ),
            ) ==
            hex(await sha256(bytes)),
        isTrue,
      );
      final corrupted = [...sealed]..[0] ^= 1;
      await expectLater(
        VerifiedMedia.open(download, [corrupted]),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
      stdout.writeln(
        'CROSS_STACK PASS HAPPY_FILE: authenticated upload/download; corrupt file refused',
      );

      // Clock checks never change the runner's clock or extend a QR's lifetime.
      for (final offset in [-86400000, -300000, 86400000, 604800000]) {
        expect(
          () => parsePairingQr(
            canonical(app.qr),
            (app.qr['issued'] as int) + offset,
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'code',
              'pair_expired',
            ),
          ),
        );
      }
      expect(
        parsePairingQr(
          canonical(app.qr),
          (app.qr['issued'] as int) + 300000,
        )['expires'],
        app.qr['expires'],
      );
      expect(
        () => parsePairingQr(canonical(app.qr), app.qr['expires'] as int),
        throwsFormatException,
      );
      stdout.writeln(
        'CROSS_STACK PASS F_CLOCK: skew and QR expiry fail closed',
      );

      expect(await app.control('/disk-full'), {
        'code': 'SQLITE_FULL',
        'unchanged': true,
      });
      stdout.writeln(
        'CROSS_STACK PASS F_DISK_FULL: failed commit leaves no sender sequence hole',
      );
      await app.control('/barrier');
      final crashAction = text(conversationA, 'cross-stack-private-crash');
      final crash = await app.send('actions', crashAction);
      await deadline(() async {
        while (!File('${inputs['root']}/barrier').existsSync()) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }());
      expect(
        (await app.snapshot())['outbox'].any(
          (row) => row['wire'] == hex(crash['wire'] as List<int>),
        ),
        isTrue,
      );
      await app.json('${inputs['supervisor']}/connector-crash', {});
      final crashReply = await app.wait(
        (m) =>
            m['operation'] == 'event' &&
            m['body']['content'] == 'echo:cross-stack-private-crash',
      );
      expect(crashReply['body']['conversationId'], conversationA);
      expect(
        (await app.rpc({
          'type': 'publish',
          'envelope': parseCanonical(crash['wire'] as List<int>),
        }))['type'],
        'stored',
      );
      app.client = app.makeClient();
      expect((await app.snapshot())['mode'], 'e2e_v1');
      stdout.writeln(
        'CROSS_STACK PASS F_CONNECTOR_KILL: SIGKILL before receive commit; same bytes recover once',
      );

      final outageAction = text(conversationB, 'cross-stack-private-outage');
      await app.send('actions', outageAction);
      await app.disconnect();
      await app.json('${inputs['supervisor']}/relay-restart', {});
      await app.connect();
      await app.wait(
        (m) =>
            m['operation'] == 'event' &&
            m['body']['content'] == 'echo:cross-stack-private-outage',
      );
      stdout.writeln(
        'CROSS_STACK PASS F_RELAY_RESTART: durable mailbox state survives local workerd restart',
      );

      // The app is offline while its stored action is processed. The separate
      // relay clock test ages the same storage contract by seven days.
      final offlineAction = text(conversationA, 'cross-stack-private-offline');
      await app.send('actions', offlineAction);
      await app.disconnect();
      await Future<void>.delayed(const Duration(seconds: 2));
      app.client = app.makeClient();
      await app.connect();
      await app.wait(
        (m) =>
            m['operation'] == 'event' &&
            m['body']['content'] == 'echo:cross-stack-private-offline',
      );
      final effects = await deadline(() async {
        for (;;) {
          final saved = protocolMap(
            jsonDecode(
              File('${inputs['root']}/effects.json').readAsStringSync(),
            ),
          );
          if (saved['answers'] == 1 && saved['counts'].length == 7) {
            return saved;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }());
      expect((effects['counts'] as Map).values.every((n) => n == 1), isTrue);
      expect(effects['errors'], 0);
      final expectedIds = {
        first['clientMessageId'],
        second['clientMessageId'],
        questionAction['clientMessageId'],
        clientMessage,
        crashAction['clientMessageId'],
        outageAction['clientMessageId'],
        offlineAction['clientMessageId'],
      };
      expect(expectedIds.length, 7);
      expect(expectedIds.containsAll((effects['counts'] as Map).keys), isTrue);
      final expectedActions = {...expectedIds, answer['answerId']};
      await deadline(() async {
        for (;;) {
          final actions = (await app.control('/state'))['actions'] as List;
          if (actions.length == expectedActions.length &&
              actions.every(
                (a) =>
                    expectedActions.contains(a['id']) &&
                    a['state'] == 'acknowledged',
              )) {
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }());
      final ackedThrough = await app.acknowledge();
      await deadline(() async {
        for (;;) {
          final delivery = (await app.control('/state'))['delivery'] as List;
          if (delivery.any((d) => d['through'] >= ackedThrough)) return;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }());
      final ids = app.messages
          .where((m) => m['operation'] == 'event')
          .map((m) => m['body']['eventId'])
          .toList();
      expect(ids.toSet().length, ids.length);
      stdout.writeln(
        'CROSS_STACK PASS F_APP_OFFLINE: committed inbox/outbox reopen; seven unique stock test effects',
      );
      stdout.writeln(
        'CROSS_STACK DART PASS: 9 mailbox attacks; text, prompt, file, isolation; 5 local fault probes',
      );
    },
    skip: inputPath == null
        ? 'Requires bash test/cross_stack/run.sh; no local servers supplied'
        : false,
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
