// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/controllers/hermes_send_lifetime.dart';

void main() {
  test(
    'same-account owner rebuild keeps duplicate until exact settlement',
    () async {
      final lifetime = HermesSendLifetime(accountIdentity: 'account-a');
      final settlement = Completer<HermesSendSettlement>();
      var staleCallbackCount = 0;
      final oldOwner = Object();
      final attempt = lifetime.begin(
        uiOwner: oldOwner,
        text: 'same private text',
        replyTargetLocalMessageId: 4,
        composerRevision: 1,
        interactionRevision: 2,
      );
      final tracked = lifetime.track(
        attempt,
        settlement.future,
        onSettled: (_, _) => staleCallbackCount++,
      );

      lifetime.detachUiOwner(oldOwner);

      expect(lifetime.hasOutstandingPayload('same private text', 4), isTrue);
      expect(lifetime.debugRetainedPayloadCount, 1);
      expect(lifetime.debugAttachedCallbackCount, 0);
      expect(attempt.debugRetainsUiOwner, isFalse);

      settlement.complete(const HermesSendSettlement.accepted());
      await tracked;

      expect(staleCallbackCount, 0);
      expect(lifetime.hasOutstandingPayload('same private text', 4), isFalse);
      expect(attempt.debugRetainsPayload, isFalse);
    },
  );

  test(
    'account exit scrubs payload and callback before a late settlement',
    () async {
      final lifetime = HermesSendLifetime(accountIdentity: 'account-a');
      final settlement = Completer<HermesSendSettlement>();
      var callbackCount = 0;
      final attempt = lifetime.begin(
        uiOwner: Object(),
        text: 'account A private text',
        replyTargetLocalMessageId: null,
        composerRevision: 1,
        interactionRevision: 1,
      );
      final tracked = lifetime.track(
        attempt,
        settlement.future,
        onSettled: (_, _) => callbackCount++,
      );

      lifetime.replaceAccount('account-b');

      expect(lifetime.debugOutstandingCount, 0);
      expect(lifetime.debugRetainedPayloadCount, 0);
      expect(lifetime.debugAttachedCallbackCount, 0);
      expect(attempt.debugRetainsPayload, isFalse);
      expect(attempt.debugHasAttachedCallback, isFalse);
      expect(attempt.debugRetainsUiOwner, isFalse);

      settlement.complete(
        HermesSendSettlement.failed(StateError('late account A failure')),
      );
      await tracked;
      expect(callbackCount, 0);
    },
  );

  test('dispose detaches never-settling attempt and route callbacks', () async {
    final lifetime = HermesSendLifetime(accountIdentity: 'account-a');
    final neverSettles = Completer<HermesSendSettlement>();
    final attempt = lifetime.begin(
      uiOwner: Object(),
      text: 'discard on dispose',
      replyTargetLocalMessageId: 9,
      composerRevision: 1,
      interactionRevision: 1,
    );
    unawaited(
      lifetime.track(attempt, neverSettles.future, onSettled: (_, _) {}),
    );
    final registry = HermesSendContinuationRegistry();
    final lateValue = Completer<int>();
    var routeCallbackCount = 0;
    final trackedValue = registry.track(
      lateValue.future,
      uiOwner: Object(),
      onValue: (_) => routeCallbackCount++,
    );

    lifetime.dispose();
    registry.dispose();

    expect(attempt.debugRetainsPayload, isFalse);
    expect(attempt.debugHasAttachedCallback, isFalse);
    expect(lifetime.debugOutstandingCount, 0);
    expect(registry.debugAttachedCallbackCount, 0);
    expect(registry.debugRetainedOwnerCount, 0);

    lateValue.complete(3);
    expect(await trackedValue, 3);
    expect(routeCallbackCount, 0);
  });

  test(
    'live same-account attempt keeps its exact callback and payload',
    () async {
      final lifetime = HermesSendLifetime(accountIdentity: 'account-a');
      final settlement = Completer<HermesSendSettlement>();
      var callbackCount = 0;
      final attempt = lifetime.begin(
        uiOwner: Object(),
        text: 'live draft',
        replyTargetLocalMessageId: null,
        composerRevision: 1,
        interactionRevision: 1,
      );
      final tracked = lifetime.track(
        attempt,
        settlement.future,
        onSettled: (_, _) => callbackCount++,
      );

      expect(attempt.debugRetainsPayload, isTrue);
      expect(attempt.debugHasAttachedCallback, isTrue);

      settlement.complete(const HermesSendSettlement.accepted());
      await tracked;
      expect(callbackCount, 1);
      expect(attempt.debugRetainsPayload, isFalse);
    },
  );
}
