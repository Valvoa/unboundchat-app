// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/home_shell_subscription_status.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../helpers/deployment_fixtures.dart';

void main() {
  late List<String> lines;
  late int calls;

  setUp(() {
    calls = 0;
    lines = [];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    addTearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  });

  Iterable<String> events() =>
      lines.where((line) => line.contains('event=subscription.status_sync'));

  test('a build without a backend neither asks nor reports', () async {
    BackendBuildProfile.debugSelectedOverride =
        BackendBuildProfile.unconfigured;
    await syncHomeShellSubscriptionStatus(() async => calls++);
    expect(calls, 0);
    expect(events(), isEmpty);
  });

  test('a build with a backend asks once and reports success', () async {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    await syncHomeShellSubscriptionStatus(() async => calls++);
    expect(calls, 1);
    expect(events().single, contains(LogEvents.subscriptionStatusSyncOk.id));
  });

  test('a failed refresh is reported and does not stop the start', () async {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    await syncHomeShellSubscriptionStatus(
      () => throw StateError('synthetic refusal'),
    );
    expect(
      events().single,
      contains(LogEvents.subscriptionStatusSyncFailed.id),
    );
  });
}
