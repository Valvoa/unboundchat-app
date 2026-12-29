// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/draft_provider.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Preferences extends Mock implements SharedPreferences {}

class _Identity extends LocalDataIdentityNotifier {
  void publish(LocalDataIdentity identity) => state = identity;
}

void main() {
  testWidgets('new-chat slots use the same restart storage as existing chats', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    ProviderContainer createContainer() => ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider.overrideWith((_, _) async => prefs),
      ],
    );
    final container = createContainer();
    final drafts = container.read(draftProvider.notifier);
    await tester.pump();
    drafts.updateDraft(null, 'Plain new chat');
    drafts.updateDraft(newChatDraftKey(7), 'Project seven');
    drafts.updateDraft(newChatDraftKey(8), 'Project eight');
    drafts.updateDraft('101', 'Existing chat');
    await tester.pump(const Duration(milliseconds: 600));
    container.dispose();

    final restored = createContainer();
    restored.read(draftProvider);
    await tester.pump();
    expect(restored.read(conversationDraftProvider(null)), 'Plain new chat');
    expect(
      restored.read(conversationDraftProvider(newChatDraftKey(7))),
      'Project seven',
    );
    expect(
      restored.read(conversationDraftProvider(newChatDraftKey(8))),
      'Project eight',
    );
    expect(restored.read(conversationDraftProvider('101')), 'Existing chat');
    final clear = restored
        .read(draftProvider.notifier)
        .captureSubmittedDraft(newChatDraftKey(7))
        .clear();
    await tester.pump();
    await clear;
    restored.dispose();

    final afterSend = createContainer();
    addTearDown(afterSend.dispose);
    afterSend.read(draftProvider);
    await tester.pump();
    expect(
      afterSend.read(conversationDraftProvider(newChatDraftKey(7))),
      isEmpty,
    );
    expect(afterSend.read(conversationDraftProvider(null)), 'Plain new chat');
    expect(
      afterSend.read(conversationDraftProvider(newChatDraftKey(8))),
      'Project eight',
    );
    expect(afterSend.read(conversationDraftProvider('101')), 'Existing chat');
  });

  testWidgets('rapid edits to two conversations both survive reconstruction', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider.overrideWith((_, _) async => prefs),
      ],
    );
    final drafts = container.read(draftProvider.notifier);
    await tester.pump();
    drafts.updateDraft('101', 'First unsent draft');
    await tester.pump(const Duration(milliseconds: 100));
    drafts.updateDraft('202', 'Second unsent draft');
    await tester.pump(const Duration(milliseconds: 600));
    container.dispose();

    final restored = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider.overrideWith((_, _) async => prefs),
      ],
    );
    addTearDown(restored.dispose);
    restored.read(draftProvider);
    await tester.pump();
    expect(
      restored.read(conversationDraftProvider('101')),
      'First unsent draft',
    );
    expect(
      restored.read(conversationDraftProvider('202')),
      'Second unsent draft',
    );
  });

  testWidgets('accepted draft cleanup preserves another pending conversation', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider.overrideWith((_, _) async => prefs),
      ],
    );
    addTearDown(container.dispose);
    final drafts = container.read(draftProvider.notifier);
    await tester.pump();
    drafts.updateDraft('101', 'Accepted draft');
    final accepted = drafts.captureSubmittedDraft('101');
    drafts.updateDraft('202', 'Keep this draft');
    final clear = accepted.clear();
    await tester.pump();
    await clear;
    await tester.pump(const Duration(milliseconds: 600));
    expect(prefs.getString('draft_101'), isNull);
    expect(prefs.getString('draft_202'), 'Keep this draft');
  });

  testWidgets('false removal result is an observable persistence failure', (
    tester,
  ) async {
    final prefs = _Preferences();
    when(prefs.getKeys).thenReturn({});
    when(() => prefs.remove(any())).thenAnswer((_) async => false);
    final container = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider.overrideWith((_, _) async => prefs),
      ],
    );
    addTearDown(container.dispose);
    final drafts = container.read(draftProvider.notifier);
    await tester.pump();
    drafts.updateDraft(null, 'Submitted');
    final failure = expectLater(
      drafts.captureSubmittedDraft(null).clear(),
      throwsStateError,
    );
    await tester.pump();
    await failure;
    expect(drafts.getDraft(null), isEmpty);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('false debounced save logs sanitized persistence failure', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final prefs = _Preferences();
    when(prefs.getKeys).thenReturn({});
    when(() => prefs.setString(any(), any())).thenAnswer((_) async => false);
    final container = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider.overrideWith((_, _) async => prefs),
      ],
    );
    addTearDown(container.dispose);
    final drafts = container.read(draftProvider.notifier);
    await tester.pump();
    drafts.updateDraft(null, 'private-draft-do-not-log');
    await tester.pump(const Duration(milliseconds: 600));
    expect(logs.any((line) => line.contains('chat_draft_save')), isTrue);
    expect(logs.join(), isNot(contains('private-draft-do-not-log')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('accepted removal waits behind an already-started save', (
    tester,
  ) async {
    final prefs = _Preferences();
    final save = Completer<bool>();
    when(prefs.getKeys).thenReturn({});
    when(() => prefs.setString(any(), any())).thenAnswer((_) => save.future);
    when(() => prefs.remove(any())).thenAnswer((_) async => true);
    final container = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider.overrideWith((_, _) async => prefs),
      ],
    );
    addTearDown(container.dispose);
    final drafts = container.read(draftProvider.notifier);
    await tester.pump();
    drafts.updateDraft(null, 'Submitted');
    final submitted = drafts.captureSubmittedDraft(null);
    await tester.pump(const Duration(milliseconds: 600));
    verify(() => prefs.setString('draft_new', 'Submitted')).called(1);
    final clear = submitted.clear();
    await tester.pump();
    verifyNever(() => prefs.remove(any()));
    save.complete(true);
    await tester.pump();
    await clear;
    verify(() => prefs.remove('draft_new')).called(1);
    expect(drafts.getDraft(null), isEmpty);
    await tester.pump(const Duration(seconds: 1));
    verifyNever(() => prefs.setString(any(), any()));
  });

  testWidgets('stuck prior-account save cannot block current-account clear', (
    tester,
  ) async {
    final guest = _Preferences();
    final account = _Preferences();
    final save = Completer<bool>();
    for (final prefs in [guest, account]) {
      when(prefs.getKeys).thenReturn({});
      when(() => prefs.remove(any())).thenAnswer((_) async => true);
    }
    when(() => guest.setString(any(), any())).thenAnswer((_) => save.future);
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(_Identity.new),
        localDataSharedPreferencesProvider.overrideWith(
          (_, identity) async => identity.isGuest ? guest : account,
        ),
      ],
    );
    addTearDown(container.dispose);
    var drafts = container.read(draftProvider.notifier);
    await tester.pump();
    drafts.updateDraft(null, 'Same');
    final old = drafts.captureSubmittedDraft(null);
    await tester.pump(const Duration(milliseconds: 600));
    (container.read(localDataIdentityProvider.notifier) as _Identity).publish(
      LocalDataIdentity.authenticated('synthetic-account'),
    );
    drafts = container.read(draftProvider.notifier);
    await tester.pump();
    drafts.updateDraft(null, 'Same');
    await old.clear();
    expect(old.isCurrent(), isFalse);
    expect(drafts.getDraft(null), 'Same');
    final clear = drafts.captureSubmittedDraft(null).clear();
    await tester.pump();
    await clear;
    verify(() => account.remove(any())).called(1);
    expect(save.isCompleted, isFalse);
    save.complete(true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a send in flight is marked per account and slot until settled', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(_Identity.new),
        localDataSharedPreferencesProvider.overrideWith((_, _) async => prefs),
      ],
    );
    addTearDown(container.dispose);
    final drafts = container.read(draftProvider.notifier);
    await tester.pump();
    drafts.updateDraft(null, 'Being sent');
    final first = drafts.markSending(null);
    final second = drafts.markSending(null);
    expect(drafts.isSending(null), isTrue);
    expect(drafts.isSending(newChatDraftKey(7)), isFalse);
    // The mark is not the text: the slot keeps it until the send settles.
    expect(drafts.getDraft(null), 'Being sent');
    first();
    first();
    expect(drafts.isSending(null), isTrue);
    void publish(LocalDataIdentity identity) =>
        (container.read(localDataIdentityProvider.notifier) as _Identity)
            .publish(identity);
    publish(LocalDataIdentity.authenticated('synthetic-account'));
    container.read(draftProvider);
    expect(drafts.isSending(null), isFalse);
    publish(const LocalDataIdentity.guest());
    container.read(draftProvider);
    expect(drafts.isSending(null), isTrue);
    second();
    expect(drafts.isSending(null), isFalse);
    await tester.pump(const Duration(seconds: 1));
  });
}
