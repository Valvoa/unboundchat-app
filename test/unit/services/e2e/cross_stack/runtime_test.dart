// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/services/e2e/device_key_headless.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_preview.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';

import 'live_app.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final inputPath = Platform.environment['CROSS_STACK_INPUTS'];
  test(
    'production app runtime against connector, mailbox and stock Hermes',
    () async {
      final inputs = protocolMap(
        jsonDecode(File(inputPath!).readAsStringSync()),
      );
      final root = inputs['root'] as String;
      final oldHttp = HttpOverrides.current;
      final oldPaths = PathProviderPlatform.instance;
      HttpOverrides.global = null;
      SecurityContext.defaultContext.setTrustedCertificates('$root/tls.crt');
      PathProviderPlatform.instance = _Paths(root);
      AppDirectories.clearCache();
      installFileStorage(root);
      final app = LiveApp(inputs);
      addTearDown(app.close);
      await app.pair(featureActions: true);
      stdout.writeln(
        'CROSS_STACK PASS APP_PAIRING: production feature actions and sealed exchange; owner-signed genesis',
      );
      const identity = LocalDataIdentity.guest();
      await SecureDatabaseEncryptionKeyStore().write(
        identity,
        hex(randomBytes(32)),
      );
      final binding = app.store.binding;
      final registry = HermesE2eGatewayStore(
        identity: identity,
        requireCurrent: () {},
      );
      await registry.paired(
        app.store,
        url: app.qr['url'] as String,
        routing: 'embedded',
      );
      final routes = await registry.gateways();
      AppDatabase openDb() => AppDatabase.forTesting(
        NativeDatabase(File('$root/app.sqlite')),
        localDataIdentity: identity,
      );
      var db = openDb();
      var repository = DriftHermesMessengerRepository(db);
      final admission = LocalDataWorkAdmissionBarrier(identity);
      final exports = LocalDataExportOperationBarrier();
      HermesMediaVaultPort vault() => repository.createMediaVault(
        identity: identity,
        allowGuestE2e: true,
        admission: admission,
        exports: exports,
        isCurrent: () => true,
      );
      var mediaVault = vault();
      final seenOffers = <String>{};
      HermesE2eRuntime runtime() => HermesE2eRuntime(
        identity: identity,
        repository: repository,
        mediaVault: mediaVault,
        connect:
            ({
              required url,
              required binding,
              required endpoint,
              required sign,
              required epoch,
              required routing,
              pairId,
              now,
            }) async => PairOfferMailbox(
              await HermesE2eMailbox.connect(
                url: url,
                binding: binding,
                endpoint: endpoint,
                sign: sign,
                epoch: epoch,
                routing: routing,
                pairId: pairId,
                now: now,
              ),
              app,
              endpoint,
              seenOffers,
            ),
        requireCurrent: () {},
      );
      var current = runtime();
      addTearDown(() async {
        await current.close();
        await mediaVault.quiesce();
        await HermesMediaVault.quiescePartition(identity);
        await db.close();
        await HermesMediaVault.releaseClosedPartition(identity);
        HttpOverrides.global = oldHttp;
        PathProviderPlatform.instance = oldPaths;
        AppDirectories.clearCache();
      });
      await current.start(routes);
      await current.gateway(
        binding,
      ); // Fail visibly if start's retry was needed.
      Future<Message> message(String text, {MessageStatus? status}) =>
          deadline(() async {
            for (;;) {
              // The runtime owns reconnection. A second reader can retain an
              // actor that its background tick has correctly retired.
              await current.tick();
              final rows = await db.select(db.messages).get();
              final found = rows.where(
                (r) =>
                    r.content == text && (status == null || r.status == status),
              );
              if (found.isNotEmpty) return found.single;
              await Future<void>.delayed(const Duration(milliseconds: 80));
            }
          }());
      Future<void> budgetRoom() async {
        final budget = await app.control('/budget');
        if ((budget['decrypt'] as int) > 10 && budget['remainingMs'] > 0) {
          stdout.writeln('CROSS_STACK WAIT: next real protocol budget window');
          await Future<void>.delayed(
            Duration(milliseconds: (budget['remainingMs'] as int) + 100),
          );
        }
      }

      final first = (await repository.createConversationWithText(
        binding,
        'cross-stack-private-runtime1',
      )).value!;
      final reply = await message('echo:cross-stack-private-runtime1');
      expect(reply.conversationId, first.localConversationId);
      final second = (await repository.createConversationWithText(
        binding,
        'cross-stack-private-runtime2',
      )).value!;
      expect(
        (await message('echo:cross-stack-private-runtime2')).conversationId,
        second.localConversationId,
      );
      expect(first.localConversationId, isNot(second.localConversationId));
      stdout.writeln(
        'CROSS_STACK PASS APP_TEXT: real runtime; two isolated conversations',
      );

      final actor = await current.gateway(binding);
      final scope = protocolMap((await app.snapshot())['appScope']);
      final after = (await repository.loadGatewayRecovery(
        binding,
      ))!.receiveCursor;
      final page = await actor.request('events', {
        'query': {
          'protocolVersion': 3,
          'accept':
              'typed_text_actions,typed_text_events,history_gaps,conversation_threads',
          ...scope,
          'after': after,
          'limit': 100,
        },
      });
      expect(
        page['events'],
        isEmpty,
        reason: 'after must exclude all prior events',
      );
      stdout.writeln(
        'CROSS_STACK PASS APP_EVENTS_AFTER: frozen after cursor honored',
      );

      await budgetRoom();
      await repository.queueText(
        conversationId: first.localConversationId,
        text: 'question',
      );
      await message('❓ Choose');
      final rows = await db.select(db.messages).get();
      final promptRow = rows.singleWhere((r) => r.content == '❓ Choose');
      final prompt = (await repository.loadPromptAnswerTarget(
        promptRow.id,
      )).prompt;
      final answered = await withHermesShownPrompt(
        prompt,
        () => current.answerPrompt(
          promptLocalMessageId: promptRow.id,
          optionId: 'c0',
        ),
      );
      expect(answered.state, HermesPromptAnswerActionState.submitted);
      expect(
        (await withHermesShownPrompt(
          prompt,
          () => current.answerPrompt(
            promptLocalMessageId: promptRow.id,
            optionId: 'c0',
          ),
        )).state,
        HermesPromptAnswerActionState.notAttempted,
      );
      stdout.writeln(
        'CROSS_STACK PASS APP_PROMPT: reviewed answer accepted once',
      );

      // Enqueue without polling the foreground actor. A separate headless reader
      // must see the encrypted response without moving any durable app state.
      await budgetRoom();
      final oracle = protocolMap(
        jsonDecode(File('$root/preview-rules.json').readAsStringSync()),
      );
      final previewText = oracle['source'] as String;
      final previewActor = await current.gateway(binding);
      await previewActor.transport.enqueue('actions', {
        'type': 'send_text',
        'channelId': first.address.rootChannelId,
        'conversationId': first.address.remoteConversationId,
        'clientMessageId': uuid(),
        'text': 'preview',
      });
      await previewActor.transport.flush();
      await current.close();
      final before = jsonEncode(await app.snapshot());
      final keys = await openHeadlessBindingKeys(
        identity: identity,
        binding: binding,
        requireCurrent: () {},
      );
      final device = await keys.publicDevice();
      final mailbox = await HermesE2eMailbox.connect(
        url: app.qr['url'] as String,
        binding: binding,
        endpoint: device['id'] as String,
        sign: keys.sign,
        epoch: 1,
        routing: 'embedded',
      );
      final reader = HermesE2ePreviewReader(state: app.store, keys: keys);
      final preview = await deadline(() async {
        for (;;) {
          final found = await reader.fetch(
            mailbox,
            eventId: 'unused',
            channelId: first.address.remoteConversationId,
            cursor: null,
            mayShowContent: () => true,
          );
          // The connector gives the exact encrypted event identity through its
          // private test control; no plaintext enters a mailbox hint.
          if (found != null) return found;
          final event = await app.control('/latest-preview');
          if (event['eventId'] != null) {
            final match = await reader.fetch(
              mailbox,
              eventId: event['eventId'] as String,
              channelId: first.address.remoteConversationId,
              mayShowContent: () => true,
            );
            if (match != null) return match;
          }
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      }());
      final expected = protocolMap(oracle['preview']);
      expect(preview.text, expected['text']);
      expect(preview.text!.length, lessThanOrEqualTo(160));
      expect(jsonEncode(await app.snapshot()), before);
      await mailbox.close();
      current = runtime();
      await current.start(routes);
      await message(previewText);
      stdout.writeln(
        'CROSS_STACK PASS APP_HEADLESS_PREVIEW: real ciphertext; relay text parity; no foreground writes',
      );

      await budgetRoom();
      final partialSend = await repository.queueText(
        conversationId: first.localConversationId,
        text: 'partial',
      );
      final partial = await message('cross-stack-private-partial');
      await deadline(() async {
        for (;;) {
          final actions = (await app.control('/state'))['actions'] as List;
          if (actions.any(
            (a) =>
                a['id'] == partialSend.clientMessageId &&
                a['state'] == 'acknowledged',
          )) {
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      }());
      await app.json('${inputs['supervisor']}/stock-restart', {});
      final finalPartial = await message(
        'cross-stack-private-partial',
        status: MessageStatus.interrupted,
      );
      expect(finalPartial.id, partial.id);
      expect(finalPartial.conversationId, first.localConversationId);
      stdout.writeln(
        'CROSS_STACK PASS APP_INTERRUPTED: stock disconnect finalizes same partial row',
      );

      await current.close();
      await mediaVault.quiesce();
      await db.close();
      await HermesMediaVault.releaseClosedPartition(identity);
      db = openDb();
      repository = DriftHermesMessengerRepository(db);
      mediaVault = vault();
      current = runtime();
      await current.start(await registry.gateways());
      expect(
        (await repository.createConversationDraft(binding)).value,
        isNotNull,
      );
      await repository.queueText(
        conversationId: first.localConversationId,
        text: 'cross-stack-private-runtime3',
      );
      expect(
        (await message('echo:cross-stack-private-runtime3')).conversationId,
        first.localConversationId,
      );
      stdout.writeln(
        'CROSS_STACK PASS APP_RESTART: persisted keys, app database, outbox and conversation survive reopen',
      );
      await budgetRoom();
      final stopped = await current.requestLiveStop(
        conversationId: first.localConversationId,
      );
      expect(stopped.state, HermesLiveStopState.requested);
      await message('stopped');
      stdout.writeln(
        'CROSS_STACK PASS APP_STOP: real typed Stop reaches stock adapter',
      );

      await budgetRoom();
      final bytes = utf8.encode('cross-stack-private-file-canary');
      final version = HermesMediaAssetVersion(uuid(), 1);
      final writer = await mediaVault.beginStore(
        HermesMediaStoreIntent(
          version: version,
          direction: HermesMessageDirection.outbound,
          kind: HermesMediaKind.document,
          mimeType: 'text/plain',
          displayName: 'private.txt',
          size: bytes.length,
        ),
      );
      try {
        await writer.write(Stream.value(bytes));
      } finally {
        await writer.close();
      }
      await repository.queueMedia(
        conversationId: first.localConversationId,
        asset: version,
        caption: 'file',
      );
      final media = await message('file-echo');
      final asset = await repository.watchMessageMedia(media.id).first;
      expect(asset, isNotNull);
      expect(await mediaVault.readVerifiedBytes(asset!.version), bytes);
      final mediaIds = jsonEncode((await app.snapshot())['mediaWireIds']);
      stdout.writeln(
        'CROSS_STACK PASS APP_MEDIA: real runtime upload/download and encrypted app vault',
      );

      await current.close();
      await mediaVault.quiesce();
      await db.close();
      await HermesMediaVault.releaseClosedPartition(identity);
      db = openDb();
      repository = DriftHermesMessengerRepository(db);
      mediaVault = vault();
      current = runtime();
      await current.start(await registry.gateways());
      expect(jsonEncode((await app.snapshot())['mediaWireIds']), mediaIds);
      expect(await mediaVault.readVerifiedBytes(asset.version), bytes);
      await deadline(() async {
        for (;;) {
          final actions = (await app.control('/state'))['actions'] as List;
          if (actions.length == 9 &&
              actions.every((a) => a['state'] == 'acknowledged')) {
            final recovery = await repository.loadGatewayRecovery(binding);
            if (recovery!.acknowledgedCursor == recovery.receiveCursor) return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      }());
    },
    skip: inputPath == null ? 'Requires bash test/cross_stack/run.sh' : false,
    timeout: const Timeout(Duration(minutes: 9)),
  );
}
