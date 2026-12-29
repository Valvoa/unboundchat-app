// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_previews.dart';
import 'package:unboundchat/features/chat/domain/hermes_home_notice.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/shared/providers/app_localizations_provider.dart';

import '../../../helpers/hermes_conversation_preview_fixture.dart';

const progressSamples = [
  '📚 skill_view([\'name\'])\n{"name": "health-information"}',
  '🐍 execute_code([\'code\'])\n{"code": "from hermes import tools"}',
  '📚 skill_view([\'name\']) {"name": "health-information"}',
  '📚 skill_view([\'name\'])\n{"name": "health"}\n'
      '🐍 execute_code([\'code\'])\n{"code": "print(1)"}',
  '📚 skill_view([\'name\'])',
  '📚 skill_view([\'name\'])\n{"name": "hea',
  '💻 terminal\n```\npython3 - <<\'PY\'\nprint(1)',
  '⏳ Working — reading a skill',
  '💬 Checking the sources',
  '[unbound:limited_copy]\n\n📚 skill_view([\'name\'])\n{"name": "hea',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('unchanged preview output does not restart the whole list', () async {
    final f = HermesConversationPreviewFixture();
    addTearDown(f.db.close);
    await f.init();
    await f.receive('Saved preview');
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(f.db),
        appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
      ],
    );
    addTearDown(container.dispose);
    var emissions = 0;
    final sub = container.listen(hermesConversationPreviewsProvider, (_, next) {
      if (next.hasValue) emissions++;
    });
    addTearDown(sub.close);
    await container.read(hermesConversationPreviewsProvider.future);
    final before = emissions;
    await (f.db.update(
      f.db.hermesChannelBindings,
    )..where((t) => t.conversationId.equals(f.conversationId))).write(
      const HermesChannelBindingsCompanion(
        displayName: Value('Hermes preview'),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(emissions, before);
    // Equal text cannot suppress changed import provenance.
    await (f.db.update(
      f.db.conversations,
    )..where((t) => t.id.equals(f.conversationId))).write(
      ConversationsCompanion(
        agentSettings: Value(
          jsonEncode({
            'historyImport': {'readOnly': true, 'importedFrom': 'telegram'},
          }),
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(emissions, before + 1);
    final current =
        container.read(hermesConversationPreviewsProvider).requireValue
            as HermesConversationPreviews;
    expect(current.importedSources[f.conversationId], 'telegram');
  });

  for (final encrypted in [false, true]) {
    final mode = encrypted ? 'Encrypted E2E' : 'Simple';
    test(
      '$mode empty imported chat retains provenance through tool progress',
      () async {
        final f = HermesConversationPreviewFixture(encrypted: encrypted);
        addTearDown(f.db.close);
        await f.init();
        await (f.db.update(
          f.db.conversations,
        )..where((c) => c.id.equals(f.conversationId))).write(
          ConversationsCompanion(
            agentSettings: Value(
              jsonEncode({
                'historyImport': {'readOnly': true, 'importedFrom': 'telegram'},
              }),
            ),
          ),
        );
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(f.db),
            appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
          ],
        );
        addTearDown(container.dispose);
        final sub = container.listen(
          hermesConversationPreviewsProvider,
          (_, _) {},
        );
        addTearDown(sub.close);
        final empty = await container.read(
          hermesConversationPreviewsProvider.future,
        );
        expect(empty, containsPair(f.conversationId, null));
        expect(
          (empty as HermesConversationPreviews).importedSources,
          containsPair(f.conversationId, 'telegram'),
        );
        await f.receive('Imported **answer**');
        for (var i = 0; i < 34; i++) {
          await f.receive(progressSamples.first);
        }
        container.invalidate(hermesConversationPreviewsProvider);
        final populated = await container.read(
          hermesConversationPreviewsProvider.future,
        );
        expect(populated, containsPair(f.conversationId, 'Imported answer'));
        expect(
          (populated as HermesConversationPreviews).importedSources,
          containsPair(f.conversationId, 'telegram'),
        );
      },
    );

    test('$mode home notice does not replace the readable preview', () async {
      final f = HermesConversationPreviewFixture(encrypted: encrypted);
      addTearDown(f.db.close);
      await f.init();
      await f.receive('The readable answer');
      await f.receive(stockHermesRelayHomeNotice);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(f.db),
          appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(
        hermesConversationPreviewsProvider,
        (_, _) {},
      );
      addTearDown(sub.close);
      expect(
        (await container.read(
          hermesConversationPreviewsProvider.future,
        ))[f.conversationId],
        'The readable answer',
      );
      await f.repository.queueText(
        conversationId: f.conversationId,
        text: stockHermesRelayHomeNotice,
      );
      await (f.db.update(f.db.messages)
            ..where((m) => m.role.equalsValue(MessageRole.user)))
          .write(MessagesCompanion(createdAt: Value(DateTime.utc(2027))));
      container.invalidate(hermesConversationPreviewsProvider);
      expect(
        (await container.read(
          hermesConversationPreviewsProvider.future,
        ))[f.conversationId],
        contains('No home channel'),
      );
    });

    test(
      '$mode malformed provenance logs once across a paged preview',
      () async {
        final f = HermesConversationPreviewFixture(encrypted: encrypted);
        addTearDown(f.db.close);
        await f.init();
        await (f.db.update(
          f.db.conversations,
        )..where((c) => c.id.equals(f.conversationId))).write(
          const ConversationsCompanion(
            agentSettings: Value('private-invalid-json'),
          ),
        );
        await f.receive('The readable answer');
        for (var i = 0; i < 34; i++) {
          await f.receive(progressSamples.first);
        }
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(f.db),
            appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
          ],
        );
        addTearDown(container.dispose);
        final sub = container.listen(
          hermesConversationPreviewsProvider,
          (_, _) {},
        );
        addTearDown(sub.close);
        final previews = await container.read(
          hermesConversationPreviewsProvider.future,
        );
        expect(previews[f.conversationId], 'The readable answer');
        expect(
          (previews as HermesConversationPreviews).importedSources,
          isEmpty,
        );
        final failures = logs.where(
          (line) => line.contains('operation=list_provenance'),
        );
        expect(failures, hasLength(1));
        expect(failures.single, contains('event=api.history_import.failed'));
        expect(failures.single, contains('errorCode=async_read_failed'));
        expect(logs.join(), isNot(contains('private-invalid-json')));
      },
    );

    for (var i = 0; i < progressSamples.length; i++) {
      test(
        '$mode stored progress $i repairs on first load and growth',
        () async {
          final f = HermesConversationPreviewFixture(encrypted: encrypted);
          addTearDown(f.db.close);
          await f.init();
          await f.repository.queueText(
            conversationId: f.conversationId,
            text: '**Please check my sources**',
          );
          await f.receive(progressSamples[i]);
          final container = ProviderContainer(
            overrides: [
              databaseProvider.overrideWithValue(f.db),
              appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
            ],
          );
          addTearDown(container.dispose);
          final sub = container.listen(
            hermesConversationPreviewsProvider,
            (_, _) {},
          );
          addTearDown(sub.close);
          expect(
            (await container.read(
              hermesConversationPreviewsProvider.future,
            ))[f.conversationId],
            'Please check my sources',
          );
          final updated = Completer<Map<int, String?>>();
          final updateSub = container.listen(
            hermesConversationPreviewsProvider,
            (_, next) {
              if (next.value?[f.conversationId] == 'The sources are ready.' &&
                  !updated.isCompleted) {
                updated.complete(next.value!);
              }
            },
          );
          addTearDown(updateSub.close);
          await f.receive('The **sources** are ready.', edit: true);
          expect(
            await updated.future,
            containsPair(f.conversationId, 'The sources are ready.'),
          );
        },
      );
    }

    test(
      '$mode mixed answer keeps prose; progress-only chat stays empty',
      () async {
        final f = HermesConversationPreviewFixture(encrypted: encrypted);
        addTearDown(f.db.close);
        await f.init();
        await f.receive(progressSamples.first);
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(f.db),
            appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
          ],
        );
        addTearDown(container.dispose);
        final sub = container.listen(
          hermesConversationPreviewsProvider,
          (_, _) {},
        );
        addTearDown(sub.close);
        expect(
          (await container.read(
            hermesConversationPreviewsProvider.future,
          ))[f.conversationId],
          isNull,
        );
        await f.receive(
          '${progressSamples.first}\n\nThe **answer** is ready.',
          edit: true,
        );
        container.invalidate(hermesConversationPreviewsProvider);
        expect(
          (await container.read(
            hermesConversationPreviewsProvider.future,
          ))[f.conversationId],
          'The answer is ready.',
        );
      },
    );

    test(
      '$mode long progress tail preserves the latest answer and search order',
      () async {
        final f = HermesConversationPreviewFixture(encrypted: encrypted);
        addTearDown(f.db.close);
        await f.init();
        await f.receive('The **previous answer**');
        for (var i = 0; i < 65; i++) {
          await f.receive(progressSamples[i % 2]);
        }
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(f.db),
            appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
          ],
        );
        addTearDown(container.dispose);
        final sub = container.listen(
          hermesConversationPreviewsProvider,
          (_, _) {},
        );
        addTearDown(sub.close);
        final previews = await container.read(
          hermesConversationPreviewsProvider.future,
        );
        expect(previews[f.conversationId], 'The previous answer');
        expect(
          logs,
          contains(
            allOf(
              contains('event=chat.hermes_preview.ok'),
              contains('source=hermes_preview'),
              contains('skipped=65'),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('health-information')));
        final projection = ConversationListProjection(f.db);
        final before = (await projection.watch().first).single;
        final after =
            (await projection
                    .watch(hermesPreviews: previews, search: 'skill_view')
                    .first)
                .single;
        expect(after.localConversationId, before.localConversationId);
        expect(after.activityAt, before.activityAt);
        expect(after.preview, 'The previous answer');
        expect((await f.db.select(f.db.messages).get()).length, 66);
      },
    );

    test('$mode user-quoted tool syntax remains readable user text', () async {
      final f = HermesConversationPreviewFixture(encrypted: encrypted);
      addTearDown(f.db.close);
      await f.init();
      await f.repository.queueText(
        conversationId: f.conversationId,
        text: progressSamples.first,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(f.db),
          appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(
        hermesConversationPreviewsProvider,
        (_, _) {},
      );
      addTearDown(sub.close);
      expect(
        (await container.read(
          hermesConversationPreviewsProvider.future,
        ))[f.conversationId],
        contains('skill_view'),
      );
    });

    test(
      '$mode headerless terminal continuation uses transcript context',
      () async {
        final f = HermesConversationPreviewFixture(encrypted: encrypted);
        addTearDown(f.db.close);
        await f.init();
        await f.receive('💻 terminal\n```\nls -la\n```');
        await f.receive('The readable explanation');
        await f.receive('```\npython3 private-command.py\n```');
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(f.db),
            appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
          ],
        );
        addTearDown(container.dispose);
        final sub = container.listen(
          hermesConversationPreviewsProvider,
          (_, _) {},
        );
        addTearDown(sub.close);
        expect(
          (await container.read(
            hermesConversationPreviewsProvider.future,
          ))[f.conversationId],
          'The readable explanation',
        );
        // A user's next turn resets terminal context; a code answer stays text.
        await f.repository.queueText(
          conversationId: f.conversationId,
          text: 'Please show the code',
        );
        await (f.db.update(
          f.db.messages,
        )..where((m) => m.role.equalsValue(MessageRole.user))).write(
          MessagesCompanion(
            createdAt: Value(DateTime.utc(2026, 10, 30, 0, 0, 3)),
          ),
        );
        await f.receive('```\nreadable_code()\n```');
        container.invalidate(hermesConversationPreviewsProvider);
        expect(
          (await container.read(
            hermesConversationPreviewsProvider.future,
          ))[f.conversationId],
          'readable_code()',
        );
      },
    );
  }

  test(
    'ordinary tool/system rows never replace readable preview or activity/search',
    () async {
      final f = HermesConversationPreviewFixture();
      addTearDown(f.db.close);
      final id = await f.db
          .into(f.db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Ordinary'));
      for (final role in [
        MessageRole.user,
        MessageRole.tool,
        MessageRole.system,
      ]) {
        await f.db
            .into(f.db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: id,
                role: role,
                status: MessageStatus.sent,
                content: role == MessageRole.user
                    ? 'Readable request'
                    : 'raw payload needle',
                createdAt: Value(DateTime.utc(2026, 10, role.index + 1)),
              ),
            );
      }
      final projection = ConversationListProjection(f.db);
      final row = (await projection.watch(search: 'needle').first).single;
      expect(row.preview, 'Readable request');
      expect(
        await MessageRepositoryImpl(f.db).watchLatestMessageContent(id).first,
        'Readable request',
      );
      expect(
        row.activityAt.toUtc(),
        DateTime.utc(2026, 10, MessageRole.tool.index + 1),
      );
      await f.db
          .into(f.db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: id,
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              content: '',
              toolCalls: const Value('[{"name":"skill_view"}]'),
              createdAt: Value(DateTime.utc(2026, 10, 5)),
            ),
          );
      expect(
        (await projection.watch().first).single.preview,
        'Readable request',
      );
      expect(
        await MessageRepositoryImpl(f.db).watchLatestMessageContent(id).first,
        'Readable request',
      );
      await f.db
          .into(f.db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: id,
              role: MessageRole.assistant,
              status: MessageStatus.cancelled,
              content: '',
              createdAt: Value(DateTime.utc(2026, 10, 6)),
            ),
          );
      final container = ProviderContainer(
        overrides: [
          messageRepositoryProvider.overrideWithValue(
            MessageRepositoryImpl(f.db),
          ),
          appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(lastMessagePreviewProvider(id), (_, _) {});
      addTearDown(sub.close);
      expect(
        await container.read(lastMessagePreviewProvider(id).future),
        'Readable request',
      );
    },
  );
}
