// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_form.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_action_target.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_search_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../helpers/hermes_send_fixture.dart';
import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

Finder _reply(int localMessageId) =>
    find.byKey(ValueKey('hermes-reply-$localMessageId'));

Finder _field() => find.byKey(const ValueKey('hermes-text-field'));

Finder _sendButton() => find.byKey(const ValueKey('hermes-send-button'));

Finder _searchField() => find.descendant(
  of: find.byType(ConversationSearchBar),
  matching: find.byType(TextField),
);

ProviderContainer _container(WidgetTester tester) => ProviderScope.containerOf(
  tester.element(find.byType(ChatScreen)),
  listen: false,
);

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  // Send checks start after both fixture identities saw the disclosure.
  setUpAll(
    () => initTestPreferences(
      values: {
        HermesSimpleModeNoticeStore.storageKey: true,
        localDataPreferenceKey(
          LocalDataIdentity.authenticated('account-b'),
          HermesSimpleModeNoticeStore.storageKey,
        ): true,
      },
    ),
  );

  testWidgets('UI choice queues through Hermes with its offering target', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    addTearDown(fixture.dispose);
    await (fixture.db.update(
      fixture.db.messages,
    )..where((row) => row.id.equals(fixture.newestMessageId))).write(
      const MessagesCompanion(
        content: Value(
          '```ui\n{"type":"choices","options":[{"label":"WB One","reply":"First reply"},{"label":"WB Two"}]}\n```',
        ),
      ),
    );
    final repository = HeldHermesSendRepository(fixture.repository);
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await tester.pumpAndSettle();
    await showNewestHermesMessage(tester);
    await tester.tap(find.text('WB One'));
    await settleHermesSend(tester);
    expect(repository.sends, hasLength(1));
    expect(
      repository.sends.single.targetLocalMessageId,
      fixture.newestMessageId,
    );
    expect(repository.sends.single.text, 'First reply');
    await tester.tap(find.text('WB Two'));
    expect(repository.sends, hasLength(1));
    repository.sends.single.release.complete();
    await tester.pumpAndSettle();
    await disposeHermesScreen(tester);
  });

  testWidgets('failed Hermes form queue keeps entered text', (tester) async {
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    addTearDown(fixture.dispose);
    await (fixture.db.update(
      fixture.db.messages,
    )..where((row) => row.id.equals(fixture.newestMessageId))).write(
      const MessagesCompanion(
        content: Value(
          '```ui\n{"type":"form","fields":[{"id":"name","label":"WB Name","kind":"text"}],"submit":"WB Submit"}\n```',
        ),
      ),
    );
    final repository = HeldHermesSendRepository(fixture.repository);
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await tester.pumpAndSettle();
    await showNewestHermesMessage(tester);
    final field = find.descendant(
      of: find.byType(UiForm),
      matching: find.byType(TextFormField),
    );
    await tester.enterText(field, 'Keep this');
    await tester.pump();
    await tester.tap(find.text('WB Submit'));
    await settleHermesSend(tester);
    expect(repository.sends, hasLength(1));
    repository.sends.single.fail(StateError('synthetic queue failure'));
    await tester.pumpAndSettle();
    expect(find.text('Keep this'), findsOneWidget);
    await disposeHermesScreen(tester);
  });

  testWidgets(
    'pending save keeps ownership and blocks resubmission until settlement',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      final repository = HeldHermesSendRepository(fixture.repository);
      addTearDown(fixture.dispose);
      addTearDown(() {
        for (final send in repository.sends) {
          if (!send.release.isCompleted) send.release.complete();
        }
      });
      await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
      await tester.pumpAndSettle();
      await showNewestHermesMessage(tester);

      await tester.tap(_reply(fixture.newestMessageId));
      await tester.enterText(_field(), 'Original unresolved reply');
      await tester.pump();
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      await tester.pump();
      expect(repository.sends, hasLength(1));
      expect(
        repository.sends.single.targetLocalMessageId,
        fixture.newestMessageId,
      );

      await tester.pump(const Duration(seconds: 6, milliseconds: 1));
      await tester.pump();

      expect(
        find.text('The request timed out. Its result may be unknown.'),
        findsNothing,
      );
      expect(
        find.descendant(
          of: _sendButton(),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(
        tester.widget<ComposerActionTarget>(_sendButton()).onActivate,
        isNull,
      );

      await tester.tap(_sendButton(), warnIfMissed: false);
      await tester.pump();
      expect(repository.sends, hasLength(1));

      await tester.enterText(_field(), 'New reply with the same target');
      await tester.pump();
      expect(
        tester.widget<ComposerActionTarget>(_sendButton()).onActivate,
        isNull,
      );
      await tester.pump();
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      await tester.pump();
      expect(repository.sends, hasLength(1));

      repository.sends.first.release.complete();
      await pumpHermesFrames(tester);

      expect(
        tester.widget<TextField>(_field()).controller!.text,
        'New reply with the same target',
      );
      expect(
        tester
            .widget<HermesChatInput>(find.byType(HermesChatInput))
            .replyTargetLocalMessageId,
        fixture.newestMessageId,
      );
      expect(
        find.descendant(
          of: _sendButton(),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsNothing,
      );
      expect(
        tester.widget<ComposerActionTarget>(_sendButton()).onActivate,
        isNotNull,
      );
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      await tester.pump();
      expect(repository.sends, hasLength(2));
      expect(
        repository.sends.last.targetLocalMessageId,
        fixture.newestMessageId,
      );
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      repository.sends.last.release.complete();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
      expect(
        tester
            .widget<HermesChatInput>(find.byType(HermesChatInput))
            .replyTargetLocalMessageId,
        isNull,
      );
      await disposeHermesScreen(tester);
    },
  );

  testWidgets('new owner send can finish first and keeps navigation ownership', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    final repository = HeldHermesSendRepository(fixture.repository);
    final replacement = HeldHermesSendRepository(fixture.repository);
    addTearDown(fixture.dispose);
    addTearDown(() {
      for (final send in [...repository.sends, ...replacement.sends]) {
        if (!send.release.isCompleted) send.release.complete();
      }
    });
    await tester.pumpWidget(
      hermesRichApp(
        fixture,
        repository,
        repository,
        chatScope: hermesChatScope(
          repository,
          repository,
          fixture.transientStore,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await showNewestHermesMessage(tester);

    await tester.tap(_reply(fixture.newestMessageId));
    await tester.enterText(_field(), 'Older unresolved text');
    await tester.pump();
    await tester.tap(_sendButton());
    await settleHermesSend(tester);
    await tester.pump(const Duration(seconds: 6, milliseconds: 1));
    await tester.pump();
    // A rebuilt owner may accept a distinct draft while the retired owner's
    // original operation still settles; its late result cannot own navigation.
    _container(tester).updateOverrides(
      hermesRichOverrides(
        fixture,
        replacement,
        replacement,
        chatScope: hermesChatScope(
          replacement,
          replacement,
          fixture.transientStore,
        ),
      ),
    );
    await pumpHermesFrames(tester);
    await tester.enterText(_field(), 'Newer accepted text');
    await tester.pump();
    await tester.pump();
    await tester.tap(_sendButton());
    await settleHermesSend(tester);
    await tester.pump();
    expect(repository.sends, hasLength(1));
    expect(replacement.sends, hasLength(1));

    replacement.sends.single.release.complete();
    await tester.pumpAndSettle();
    final newerMessage = await (fixture.db.select(
      fixture.db.messages,
    )..where((row) => row.content.equals('Newer accepted text'))).getSingle();
    expect(
      tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .searchNavigationTarget
          ?.messageId,
      newerMessage.id,
    );
    expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);

    repository.sends.first.release.complete();
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .searchNavigationTarget
          ?.messageId,
      newerMessage.id,
    );
    expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
    await disposeHermesScreen(tester);
  });

  testWidgets('normal settled send still clears its exact draft and reply', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    final repository = HeldHermesSendRepository(fixture.repository);
    addTearDown(fixture.dispose);
    addTearDown(() {
      for (final send in repository.sends) {
        if (!send.release.isCompleted) send.release.complete();
      }
    });
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await tester.pumpAndSettle();
    await showNewestHermesMessage(tester);

    await tester.tap(_reply(fixture.newestMessageId));
    await tester.enterText(_field(), 'Ordinary success');
    await tester.pump();
    await tester.tap(_sendButton());
    await settleHermesSend(tester);
    await tester.pump();
    repository.sends.single.release.complete();
    await tester.pumpAndSettle();

    expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
    expect(
      tester
          .widget<HermesChatInput>(find.byType(HermesChatInput))
          .replyTargetLocalMessageId,
      isNull,
    );
    expect(
      repository.sends.single.targetLocalMessageId,
      fixture.newestMessageId,
    );
    await disposeHermesScreen(tester);
  });

  testWidgets(
    'normal A failure after repository replacement cannot touch B feedback',
    (tester) async {
      final first = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      final second = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      final repositoryA = HeldHermesSendRepository(first.repository);
      final repositoryB = HeldHermesSendRepository(second.repository);
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      addTearDown(() {
        for (final send in [...repositoryA.sends, ...repositoryB.sends]) {
          if (!send.release.isCompleted) send.release.complete();
        }
      });
      await tester.pumpWidget(
        hermesRichApp(
          first,
          repositoryA,
          repositoryA,
          chatScope: hermesChatScope(
            repositoryA,
            repositoryA,
            first.transientStore,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await showNewestHermesMessage(tester);
      await tester.tap(_reply(first.newestMessageId));
      await tester.enterText(_field(), 'Private A failure');
      await tester.pump();
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      await tester.pump();

      _container(tester).updateOverrides(
        hermesRichOverrides(
          second,
          repositoryB,
          repositoryB,
          statusStore: second.transientStore,
          chatScope: hermesChatScope(
            repositoryB,
            repositoryB,
            second.transientStore,
          ),
        ),
      );
      await pumpHermesFrames(tester);
      await showNewestHermesMessage(tester);
      await tester.tap(_reply(second.newestMessageId));
      await tester.enterText(_field(), 'Current B draft');
      await tester.pump();
      expect(
        tester.widget<HermesChatInput>(find.byType(HermesChatInput)).enabled,
        isTrue,
      );
      expect(tester.widget<TextField>(_field()).enabled, isTrue);
      expect(
        tester.widget<ComposerActionTarget>(_sendButton()).onActivate,
        isNotNull,
      );
      await tester.pump();
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      await tester.pump();
      expect(repositoryB.sends, hasLength(1));
      expect(
        find.descendant(
          of: _sendButton(),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
      await pumpHermesFrames(tester);
      await tester.enterText(_searchField(), 'needle');
      await pumpHermesFrames(tester);
      final navigation = tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .searchNavigationTarget;

      repositoryA.sends.single.fail(StateError('private A failed'));
      await pumpHermesFrames(tester);

      expect(find.text('Failed to send'), findsNothing);
      expect(
        tester.widget<TextField>(_field()).controller!.text,
        'Current B draft',
      );
      expect(
        tester
            .widget<HermesChatInput>(find.byType(HermesChatInput))
            .replyTargetLocalMessageId,
        second.newestMessageId,
      );
      expect(find.byType(ConversationSearchBar), findsOneWidget);
      expect(
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .searchNavigationTarget,
        same(navigation),
      );
      expect(
        find.descendant(
          of: _sendButton(),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      repositoryB.sends.single.release.complete();
      await pumpHermesFrames(tester);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets('unavailable A reply after replacement cannot report inside B', (
    tester,
  ) async {
    final first = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    final second = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    final repositoryA = HeldHermesSendRepository(first.repository);
    final repositoryB = HeldHermesSendRepository(second.repository);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    addTearDown(() {
      for (final send in repositoryA.sends) {
        if (!send.release.isCompleted) send.release.complete();
      }
    });
    await tester.pumpWidget(
      hermesRichApp(
        first,
        repositoryA,
        repositoryA,
        chatScope: hermesChatScope(
          repositoryA,
          repositoryA,
          first.transientStore,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await showNewestHermesMessage(tester);
    await tester.tap(_reply(first.newestMessageId));
    await tester.enterText(_field(), 'Private A unavailable reply');
    await tester.pump();
    await tester.tap(_sendButton());
    await settleHermesSend(tester);
    await tester.pump();

    _container(tester).updateOverrides(
      hermesRichOverrides(
        second,
        repositoryB,
        repositoryB,
        statusStore: second.transientStore,
        chatScope: hermesChatScope(
          repositoryB,
          repositoryB,
          second.transientStore,
        ),
      ),
    );
    await pumpHermesFrames(tester);
    await tester.enterText(_field(), 'B stays private');
    repositoryA.sends.single.fail(
      const HermesMessengerException(
        HermesMessengerFailure.replyTargetUnavailable,
      ),
    );
    await pumpHermesFrames(tester);

    expect(
      find.text(
        'The original message is no longer available. '
        'Send a new message instead.',
      ),
      findsNothing,
    );
    expect(
      tester.widget<TextField>(_field()).controller!.text,
      'B stays private',
    );
    await disposeHermesScreen(tester);
  });

  testWidgets('same owner known failure reports and permits retry', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    final repository = HeldHermesSendRepository(fixture.repository);
    addTearDown(fixture.dispose);
    addTearDown(() {
      for (final send in repository.sends) {
        if (!send.release.isCompleted) send.release.complete();
      }
    });
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await tester.pumpAndSettle();
    await tester.enterText(_field(), 'Retry this exact text');
    await tester.pump();
    await tester.tap(_sendButton());
    await settleHermesSend(tester);
    await tester.pump();
    repository.sends.single.fail(StateError('known current failure'));
    await pumpHermesFrames(tester);

    expect(find.text('Failed to send'), findsOneWidget);
    expect(
      tester.widget<TextField>(_field()).controller!.text,
      'Retry this exact text',
    );
    expect(
      tester.widget<ComposerActionTarget>(_sendButton()).onActivate,
      isNotNull,
    );
    await tester.pump();
    await tester.tap(_sendButton());
    await settleHermesSend(tester);
    await tester.pump();
    expect(repository.sends, hasLength(2));
    repository.sends.last.release.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
    await disposeHermesScreen(tester);
  });

  testWidgets('same owner unavailable reply uses its exact localized message', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    final repository = HeldHermesSendRepository(fixture.repository);
    addTearDown(fixture.dispose);
    addTearDown(() {
      for (final send in repository.sends) {
        if (!send.release.isCompleted) send.release.complete();
      }
    });
    await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
    await tester.pumpAndSettle();
    await showNewestHermesMessage(tester);
    await tester.tap(_reply(fixture.newestMessageId));
    await tester.enterText(_field(), 'Unavailable current reply');
    await tester.pump();
    await tester.tap(_sendButton());
    await settleHermesSend(tester);
    await tester.pump();
    repository.sends.single.fail(
      const HermesMessengerException(
        HermesMessengerFailure.replyTargetUnavailable,
      ),
    );
    await pumpHermesFrames(tester);

    expect(
      find.text(
        'The original message is no longer available. '
        'Send a new message instead.',
      ),
      findsOneWidget,
    );
    expect(
      tester.widget<ComposerActionTarget>(_sendButton()).onActivate,
      isNotNull,
    );
    await disposeHermesScreen(tester);
  });

  testWidgets(
    'same-account repository rebuild keeps unknown duplicate blocked',
    (tester) async {
      final first = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      final second = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      final repositoryA = HeldHermesSendRepository(first.repository);
      final repositoryB = HeldHermesSendRepository(second.repository);
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      addTearDown(() {
        for (final send in [...repositoryA.sends, ...repositoryB.sends]) {
          if (!send.release.isCompleted) send.release.complete();
        }
      });
      await tester.pumpWidget(
        hermesRichApp(
          first,
          repositoryA,
          repositoryA,
          chatScope: hermesChatScope(
            repositoryA,
            repositoryA,
            first.transientStore,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(_field(), 'One unknown delivery');
      await tester.pump();
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      await tester.pump(const Duration(seconds: 6, milliseconds: 1));
      await tester.pump();
      expect(repositoryA.sends, hasLength(1));

      _container(tester).updateOverrides(
        hermesRichOverrides(
          second,
          repositoryB,
          repositoryB,
          statusStore: second.transientStore,
          chatScope: hermesChatScope(
            repositoryB,
            repositoryB,
            second.transientStore,
          ),
        ),
      );
      await pumpHermesFrames(tester);
      expect(
        tester.widget<TextField>(_field()).controller!.text,
        'One unknown delivery',
      );
      expect(
        tester.widget<ComposerActionTarget>(_sendButton()).onActivate,
        isNull,
      );
      await tester.tap(_sendButton(), warnIfMissed: false);
      await tester.pump();
      expect(repositoryB.sends, isEmpty);

      repositoryA.sends.single.release.complete();
      await pumpHermesFrames(tester);
      expect(
        tester.widget<ComposerActionTarget>(_sendButton()).onActivate,
        isNotNull,
      );
      await tester.pump();
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      await tester.pump();
      expect(repositoryB.sends, hasLength(1));
      repositoryB.sends.single.release.complete();
      await tester.pumpAndSettle();
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'late known failure after timeout reports without touching newer intent',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      final repository = HeldHermesSendRepository(fixture.repository);
      addTearDown(fixture.dispose);
      addTearDown(() {
        for (final send in repository.sends) {
          if (!send.release.isCompleted) send.release.complete();
        }
      });
      await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
      await tester.pumpAndSettle();
      await showNewestHermesMessage(tester);
      await tester.tap(_reply(fixture.newestMessageId));
      await tester.enterText(_field(), 'Old unknown attempt');
      await tester.pump();
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      await tester.pump(const Duration(seconds: 6, milliseconds: 1));
      await tester.pump();
      expect(find.text('Failed to send'), findsNothing);
      expect(
        find.text('The request timed out. Its result may be unknown.'),
        findsNothing,
      );

      await tester.enterText(_field(), 'New attempt stays here');
      await tester.pump();
      await tester.pump();
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      await tester.pump();
      expect(repository.sends, hasLength(1));
      await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
      await pumpHermesFrames(tester);
      await tester.enterText(_searchField(), 'needle');
      await pumpHermesFrames(tester);
      final navigation = tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .searchNavigationTarget;

      repository.sends.first.fail(StateError('old attempt now failed'));
      await pumpHermesFrames(tester);

      expect(find.text('Failed to send'), findsOneWidget);
      expect(
        tester.widget<TextField>(_field()).controller!.text,
        'New attempt stays here',
      );
      expect(
        tester
            .widget<HermesChatInput>(find.byType(HermesChatInput))
            .replyTargetLocalMessageId,
        fixture.newestMessageId,
      );
      expect(find.byType(ConversationSearchBar), findsOneWidget);
      expect(
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .searchNavigationTarget,
        same(navigation),
      );
      expect(
        find.descendant(
          of: _sendButton(),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsNothing,
      );
      expect(
        tester.widget<ComposerActionTarget>(_sendButton()).onActivate,
        isNotNull,
      );
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      expect(repository.sends, hasLength(2));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      repository.sends.last.release.complete();
      await pumpHermesFrames(tester);
      await disposeHermesScreen(tester);
    },
  );

  testWidgets(
    'dispose scrubs draft before a never-settling send can retain it',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      final repository = HeldHermesSendRepository(fixture.repository);
      addTearDown(fixture.dispose);
      addTearDown(() {
        for (final send in repository.sends) {
          if (!send.release.isCompleted) send.release.complete();
        }
      });
      await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
      await tester.pumpAndSettle();
      await tester.enterText(_field(), 'Sensitive disposed draft');
      final controller = tester.widget<TextField>(_field()).controller!;
      await tester.pump();
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      await tester.pump();
      expect(repository.sends, hasLength(1));

      await disposeHermesScreen(tester);

      expect(controller.text, isEmpty);
      repository.sends.single.fail(StateError('late disposed error'));
      await pumpHermesFrames(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'real account change clears A content and fences its late error',
    (tester) async {
      final identityB = LocalDataIdentity.authenticated('account-b');
      final first = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      final second = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
        identity: identityB,
      );
      expect(second.db.localDataIdentity, identityB);
      final repositoryA = HeldHermesSendRepository(first.repository);
      final repositoryB = HeldHermesSendRepository(second.repository);
      const identityA = LocalDataIdentity.guest();
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      addTearDown(() {
        for (final send in [...repositoryA.sends, ...repositoryB.sends]) {
          if (!send.release.isCompleted) send.release.complete();
        }
      });
      await tester.pumpWidget(
        hermesIdentityDrivenRichApp(
          first: first,
          second: second,
          repositoryA: repositoryA,
          repositoryB: repositoryB,
          identityA: identityA,
          identityB: identityB,
        ),
      );
      await tester.pumpAndSettle();
      await showNewestHermesMessage(tester);
      await tester.tap(_reply(first.newestMessageId));
      await tester.enterText(_field(), 'A content must leave with A');
      await tester.pump();
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      await tester.pump();
      expect(repositoryA.sends, hasLength(1));

      _container(
        tester,
      ).read(localDataIdentityProvider.notifier).setForTesting(identityB);
      await pumpHermesFrames(tester);

      expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
      expect(
        tester
            .widget<HermesChatInput>(find.byType(HermesChatInput))
            .replyTargetLocalMessageId,
        isNull,
      );
      await tester.enterText(_field(), 'Current B delivery');
      await tester.pump();
      await tester.tap(_sendButton());
      await settleHermesSend(tester);
      await tester.pump();
      expect(repositoryB.sends, hasLength(1));

      repositoryA.sends.single.fail(StateError('late account A failure'));
      await pumpHermesFrames(tester);
      expect(find.text('Failed to send'), findsNothing);
      expect(
        tester.widget<TextField>(_field()).controller!.text,
        'Current B delivery',
      );
      expect(
        find.descendant(
          of: _sendButton(),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );

      repositoryB.sends.single.release.complete();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
      await disposeHermesScreen(tester);
    },
  );
}
