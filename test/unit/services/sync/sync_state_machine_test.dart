// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';

void main() {
  late SyncStateMachine state;

  setUp(() {
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
  });

  tearDown(() {
    state.dispose();
  });

  test('acquire emits true', () async {
    final emission = expectLater(state.activityStream, emits(true));

    state.acquireLock();

    await emission;
    expect(state.isSyncing, isTrue);
  });

  test('release emits false', () async {
    state.acquireLock();
    final emission = expectLater(state.activityStream, emits(false));

    state.releaseLock();

    await emission;
    expect(state.isSyncing, isFalse);
  });

  test('double release emits nothing', () async {
    final events = <bool>[];
    final subscription = state.activityStream.listen(events.add);
    addTearDown(subscription.cancel);

    state.acquireLock();
    state.releaseLock();
    state.releaseLock();
    await Future<void>.delayed(Duration.zero);

    expect(events, [true, false]);
  });

  test('lock transitions do not change current status', () {
    final initialStatus = state.currentStatus;

    state.acquireLock();
    state.releaseLock();

    expect(state.currentStatus, same(initialStatus));
  });
}
