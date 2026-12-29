// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/chat/data/providers/draft_provider.dart';

import '../../helpers/test_app.dart';
import 'helpers/new_chat_targets_fixture.dart';

/// A target switch while a first model send is still in flight leaves the
/// model's text where it was: the agent field, the slot and the stored copy
/// match the release before the draft moved with a switch.
void main() {
  setUp(() async {
    await initTestPreferences(values: {'helper_transcription_enabled': false});
  });

  /// Types into the model field and lets its debounced save reach the disk.
  Future<void> typeModel(WidgetTester tester, String text) async {
    await tester.enterText(modelField, text);
    await tester.pump(const Duration(seconds: 1));
  }

  RuntimeSendResult result({required bool accepted}) => RuntimeSendResult(
    status: accepted
        ? RuntimeSendStatus.started
        : RuntimeSendStatus.serviceUnavailable,
  );

  for (final accepted in [true, false]) {
    testWidgets('switching to the agent during a model send carries nothing: '
        'accepted=$accepted', (tester) async {
      final admission = Completer<RuntimeSendResult>();
      final started = <String>[];
      await withNewChatTargets(
        tester,
        (t) async {
          t.facade.route = RuntimeRoute.v2Plain;
          t.facade.sendResult = (_) => admission.future;
          await typeModel(tester, 'Model text in flight');
          await sendModel(tester, t.facade);
          t.go(toAgent);
          await tester.pumpAndSettle();
          expect(agentText(tester), isEmpty);
          expect(await storedNewChatDraft(), 'Model text in flight');
          await tester.tap(agentSend, warnIfMissed: false);
          await tester.pump();
          admission.complete(result(accepted: accepted));
          await tester.pumpAndSettle();
          await tester.pump(const Duration(seconds: 1));
          expect(agentText(tester), isEmpty);
          expect(
            await storedNewChatDraft(),
            accepted ? isNull : 'Model text in flight',
          );
          expect(started, isEmpty);
          expect(t.facade.sends, hasLength(1));
          t.go(toModel);
          await tester.pumpAndSettle();
          expect(
            modelText(tester),
            accepted ? isEmpty : 'Model text in flight',
          );
        },
        start: (_, text) async {
          started.add(text);
          return 99;
        },
      );
    });
  }

  for (final openAtFailure in ['agent', 'model']) {
    testWidgets(
      'a model send that fails after a switch to the agent and new typing: '
      'open at failure=$openAtFailure',
      (tester) async {
        final admission = Completer<RuntimeSendResult>();
        await withNewChatTargets(tester, (t) async {
          t.facade.route = RuntimeRoute.v2Plain;
          t.facade.sendResult = (_) => admission.future;
          await typeModel(tester, 'Model text A');
          await sendModel(tester, t.facade);
          t.go(toAgent);
          await tester.pumpAndSettle();
          await tester.enterText(agentField, 'Agent text B');
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));
          expect(await storedNewChatDraft(), 'Model text A');
          if (openAtFailure == 'model') {
            t.go(toModel);
            await tester.pumpAndSettle();
            expect(modelText(tester), 'Model text A');
          }
          admission.complete(result(accepted: false));
          await tester.pumpAndSettle();
          await tester.pump(const Duration(seconds: 1));
          if (openAtFailure == 'agent') {
            expect(agentText(tester), 'Agent text B');
            t.go(toModel);
            await tester.pumpAndSettle();
          }
          expect(modelText(tester), 'Model text A');
          expect(await storedNewChatDraft(), 'Model text A');
          expect(t.facade.sends, hasLength(1));
        });
      },
    );
  }

  testWidgets(
    'a kill before admission, after a switch to the agent and new typing, '
    'restores the model text',
    (tester) async {
      final admission = Completer<RuntimeSendResult>();
      await withNewChatTargets(tester, (t) async {
        t.facade.route = RuntimeRoute.v2Plain;
        t.facade.sendResult = (_) => admission.future;
        await typeModel(tester, 'Model text A');
        await sendModel(tester, t.facade);
        t.go(toAgent);
        await tester.pumpAndSettle();
        await tester.enterText(agentField, 'Agent text B');
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(agentText(tester), 'Agent text B');
        expect(await storedNewChatDraft(), 'Model text A');
        // A restart: a new draft store that reads only what was stored.
        final restarted = ProviderContainer();
        addTearDown(restarted.dispose);
        restarted.read(draftProvider);
        await tester.pump();
        expect(restarted.read(conversationDraftProvider(null)), 'Model text A');
        admission.complete(result(accepted: false));
        await tester.pumpAndSettle();
      });
    },
  );

  testWidgets(
    'an account switch and back, after a switch to the agent and new typing, '
    'keeps the model text',
    (tester) async {
      final admission = Completer<RuntimeSendResult>();
      await withNewChatTargets(tester, (t) async {
        t.facade.route = RuntimeRoute.v2Plain;
        t.facade.sendResult = (_) => admission.future;
        await typeModel(tester, 'Model text A');
        await sendModel(tester, t.facade);
        t.go(toAgent);
        await tester.pumpAndSettle();
        await tester.enterText(agentField, 'Agent text B');
        await tester.pump();
        final identity = ProviderScope.containerOf(
          tester.element(agentField),
        ).read(localDataIdentityProvider.notifier);
        identity.setForTesting(
          LocalDataIdentity.authenticated('synthetic-account'),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        identity.setForTesting(const LocalDataIdentity.guest());
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(agentText(tester), isEmpty);
        expect(await storedNewChatDraft(), 'Model text A');
        admission.complete(result(accepted: false));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 1));
        expect(agentText(tester), isEmpty);
        expect(await storedNewChatDraft(), 'Model text A');
        t.go(toModel);
        await tester.pumpAndSettle();
        expect(modelText(tester), 'Model text A');
        expect(t.facade.sends, hasLength(1));
      });
    },
  );
}
