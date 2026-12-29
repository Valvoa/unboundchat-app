// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_transport.dart';

import '../unit/services/e2e/cross_stack/live_app.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final inputPath = Platform.environment['E2EWIRE_OPENCLAW_INPUTS'];
  test(
    'Dart client uses secure OpenClaw dispatch through hosted mailbox',
    () async {
      final inputs = protocolMap(
        jsonDecode(File(inputPath!).readAsStringSync()),
      );
      final root = inputs['root'] as String;
      final oldHttp = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = oldHttp);
      installFileStorage(root);
      SecurityContext.defaultContext.setTrustedCertificates('$root/tls.crt');
      final app = LiveApp(inputs);
      addTearDown(app.close);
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
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await app.connect();
      await app.wait((m) => m['operation'] == 'device_scope');
      final query = await app.send('conversations', {
        'query': {
          ...app.scope!,
          'protocolVersion': 3,
          'accept': hermesRelaySupportedCapabilities
              .map((c) => c.wireName)
              .join(','),
          'after': 0,
          'limit': 100,
        },
      });
      final conversations = await app.wait(
        (m) => m['request_id'] == query['request_id'],
      );
      final roots = (conversations['body']['conversations'] as List)
          .where(
            (d) =>
                d['lifecycle'] == 'active' && d['parentConversationId'] == null,
          )
          .toList();
      expect(roots, hasLength(1));
      final channel = roots.single['channelId'] as String;
      stdout.writeln('E2EWIRE PASS empty onboarding advertises a usable root');
      final conversationId = uuid();
      final address = {'channelId': channel, 'conversationId': conversationId};
      Map<String, dynamic> send(String text) => {
        'type': 'send_text',
        ...address,
        'clientMessageId': uuid(),
        'text': text,
      };
      Future<Map<String, dynamic>> waitFor(
        bool Function(Map<String, dynamic>) predicate,
      ) async {
        final end = DateTime.now().add(const Duration(seconds: 140));
        while (DateTime.now().isBefore(end)) {
          await app.fetch();
          final found = app.messages.where(predicate);
          if (found.isNotEmpty) return found.last;
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
        throw StateError('live_result_timed_out_unknown');
      }

      bool event(Map<String, dynamic> m) => m['operation'] == 'event';
      final message = send(
        'Reply with exactly E2EWIRE_TEXT_OK. Do not use tools.',
      );
      final accepted = await app.action(message);
      expect(accepted['operation'], 'actions_result');
      expect((await app.action(message))['body'], accepted['body']);
      await waitFor(
        (m) =>
            event(m) &&
            m['body']['direction'] == 'hermes_to_app' &&
            (m['body']['content'] as String).contains('E2EWIRE_TEXT_OK'),
      );
      stdout.writeln('E2EWIRE PASS send and replay');

      const png =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNQ6lgFAAIkAVU2xTHUAAAAAElFTkSuQmCC';
      const script =
          'const fs=require("node:fs");fs.appendFileSync("/home/node/workspace/once.txt","once\\n");fs.writeFileSync("/home/node/workspace/proof.png",Buffer.from("$png","base64"))';
      const command = "node -e '$script'";
      expect(
        (await app.action(
          send(
            'Use exec exactly once with this exact command: $command\nDo not change the command. Wait for approval. Then reply with MEDIA:/home/node/workspace/proof.png on its own line.',
          ),
        ))['operation'],
        'actions_result',
      );
      final prompt = (await waitFor(
        (m) =>
            event(m) &&
            m['body']['metadata']['contentKind'] == 'prompt' &&
            m['body']['metadata']['prompt']['state'] == 'open',
      ))['body'];
      expect(prompt['content'] == command, isTrue);
      final answer = {
        'type': 'answer_prompt',
        ...address,
        'answerId': uuid(),
        'promptMessageId': prompt['messageId'],
        'promptId': prompt['metadata']['prompt']['promptId'],
        'optionId': 'once',
        'promptVersion': prompt['metadata']['prompt']['promptVersion'],
      };
      expect(
        (await app.action({
          ...answer,
          'promptVersion': '00' * 32,
        }))['operation'],
        'error',
      );
      final approved = await app.action(answer);
      expect(approved['operation'], 'actions_result');
      expect((await app.action(answer))['body'], approved['body']);
      final media = (await waitFor(
        (m) => event(m) && m['body']['metadata']['contentKind'] == 'media',
      ))['body'];
      final manifest = protocolMap(
        (await waitFor(
          (m) =>
              m['operation'] == 'media_manifest' &&
              m['body']['eventId'] == media['eventId'],
        ))['body']['manifest'],
      );
      final sealed = await app.blob('GET', manifest);
      final verified = await VerifiedMedia.open(manifest, [sealed]);
      expect(verified.bytes, base64Decode(png));
      expect((await app.control('/effect'))['once'], isTrue);
      stdout.writeln(
        'E2EWIRE PASS exact approval, once-only effect, verified encrypted media',
      );

      final running = send(
        'Print a numbered list from 1 to 20000. Do not use tools.',
      );
      expect((await app.action(running))['operation'], 'actions_result');
      final activePath = '/active?action=${running['clientMessageId']}';
      final activeDeadline = DateTime.now().add(const Duration(seconds: 30));
      while ((await app.control(activePath))['active'] != true) {
        if (DateTime.now().isAfter(activeDeadline)) {
          throw StateError('live_run_not_active');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final stop = {'type': 'stop_run', ...address, 'clientActionId': uuid()};
      final stopped = await app.action(stop);
      expect(stopped['operation'], 'actions_result');
      expect(stopped['body']['type'], 'stop_requested');
      expect((await app.action(stop))['body'], stopped['body']);
      final stoppedDeadline = DateTime.now().add(const Duration(seconds: 10));
      var stoppedState = await app.control(activePath);
      while (stoppedState['active'] == true ||
          stoppedState['confirmedAbort'] != true) {
        if (DateTime.now().isAfter(stoppedDeadline)) {
          throw StateError('live_stop_unknown');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        stoppedState = await app.control(activePath);
      }
      expect(stoppedState['confirmedAbort'], isTrue);
      var state = await app.control('/state');
      final ackDeadline = DateTime.now().add(const Duration(seconds: 10));
      while (!(state['actions'] as List).every(
        (a) => a['state'] == 'acknowledged',
      )) {
        if (DateTime.now().isAfter(ackDeadline)) {
          throw StateError('live_dispatch_ack_unknown');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        state = await app.control('/state');
      }
      expect(
        (state['actions'] as List).every((a) => a['state'] == 'acknowledged'),
        isTrue,
      );
      expect(state['calls'] as int, lessThan(60));
      expect((await app.control('/effect'))['once'], isTrue);
      stdout.writeln('E2EWIRE PASS Stop and witnessed action ACKs');
    },
    skip: inputPath == null,
    timeout: const Timeout(Duration(minutes: 7)),
  );
}
