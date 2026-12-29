// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';

import '../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final closePartition in [false, true]) {
    test(
      'legacy held policy ${closePartition ? 'partition closure' : 'Stop'} settles before late rejection',
      () async {
        final db = createTestDatabase();
        final barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
        final entered = Completer<void>();
        final preferences = Completer<SharedPreferences>();
        var providerLookups = 0;
        var assistantCreates = 0;
        final conversations = ConversationRepositoryImpl(db);
        final conversation = await conversations.createConversation(
          title: 'Synthetic legacy startup',
        );
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            localDataWorkAdmissionBarrierProvider.overrideWithValue(barrier),
            localDataSharedPreferencesProvider(
              db.localDataIdentity,
            ).overrideWith((_) {
              entered.complete();
              return preferences.future;
            }),
            conversationRepositoryProvider.overrideWithValue(conversations),
            asyncOpenRouterServiceProvider.overrideWith((_) async {
              providerLookups++;
              return null;
            }),
            chatStreamingServiceProvider.overrideWith((ref) {
              final service = ChatStreamingService(ref);
              ref.onDispose(service.dispose);
              return service;
            }),
          ],
        );
        final service = container.read(chatStreamingServiceProvider);
        var settled = false;
        Object? failure;
        final started = service
            .startStreaming(
              conversationId: conversation.id,
              assistantMessageId: null,
              model: const UnifiedModel(
                id: 'synthetic-image',
                name: 'Synthetic image route',
                provider: ApiProviderType.openRouter,
                supportsImageGeneration: true,
              ),
              messages: const [
                ChatMessage(role: 'user', content: 'Synthetic input'),
              ],
              userMessage: 'Synthetic input',
              createAssistantMessage: () async {
                assistantCreates++;
                return null;
              },
            )
            .then<void>(
              (_) => settled = true,
              onError: (Object error, StackTrace stack) {
                failure = error;
                settled = true;
              },
            );
        try {
          await entered.future.timeout(const Duration(seconds: 2));
          if (closePartition) {
            await barrier.closeAndWait().timeout(const Duration(seconds: 2));
          } else {
            await service
                .cancelSession(conversation.id)
                .timeout(const Duration(seconds: 2));
          }
          expect(
            settled,
            isTrue,
            reason: 'The registered startup must settle without preferences',
          );
          expect(failure, isA<AiTransferAdmissionException>());
          expect(providerLookups, 0);
          expect(assistantCreates, 0);
          expect(await db.select(db.messages).get(), isEmpty);
        } finally {
          preferences.completeError(
            StateError('Synthetic late policy failure'),
          );
          await started.timeout(const Duration(seconds: 2));
          container.dispose();
          await db.close();
        }
        expect(providerLookups, 0);
        expect(assistantCreates, 0);
      },
    );
  }
  for (final closePartition in [false, true]) {
    test(
      'legacy title held policy ${closePartition ? 'closure' : 'Stop'} observes late rejection without publication',
      () async {
        final db = createTestDatabase();
        final barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
        final entered = Completer<void>();
        final preferences = Completer<SharedPreferences>();
        final conversations = ConversationRepositoryImpl(db);
        final conversation = await conversations.createConversation(
          title: 'New Chat',
        );
        var providerLookups = 0;
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            localDataWorkAdmissionBarrierProvider.overrideWithValue(barrier),
            localDataSharedPreferencesProvider(
              db.localDataIdentity,
            ).overrideWith((_) {
              entered.complete();
              return preferences.future;
            }),
            conversationRepositoryProvider.overrideWithValue(conversations),
            asyncOpenRouterServiceProvider.overrideWith((_) async {
              providerLookups++;
              return null;
            }),
            chatStreamingServiceProvider.overrideWith((ref) {
              final service = ChatStreamingService(ref);
              ref.onDispose(service.dispose);
              return service;
            }),
          ],
        );
        final service = container.read(chatStreamingServiceProvider);
        var settled = false;
        final title = service
            .triggerTitleGeneration(
              conversationId: conversation.id,
              userMessage: 'Synthetic title input',
            )
            .then((_) => settled = true);
        try {
          await entered.future.timeout(const Duration(seconds: 2));
          if (closePartition) {
            await barrier.closeAndWait().timeout(const Duration(seconds: 2));
          } else {
            await service
                .cancelSession(conversation.id)
                .timeout(const Duration(seconds: 2));
          }
          expect(settled, isTrue);
          expect(providerLookups, 0);
          expect(
            (await conversations.getConversation(conversation.id))!.title,
            'New Chat',
          );
        } finally {
          preferences.completeError(
            StateError('Synthetic late title policy failure'),
          );
          await title.timeout(const Duration(seconds: 2));
          container.dispose();
          await db.close();
        }
      },
    );
  }
}
