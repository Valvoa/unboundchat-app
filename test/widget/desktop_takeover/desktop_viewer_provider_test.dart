// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/desktop_takeover/application/desktop_viewer_providers.dart';
import 'package:unboundchat/features/desktop_takeover/application/deferred_desktop_viewer.dart';
import 'package:unboundchat/features/desktop_takeover/domain/desktop_viewer.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

import 'viewer_fixture.dart';

class Lock extends AppLockService {
  void setLocked(bool locked) {
    state = state.copyWith(isLocked: locked, noCredentialNoticePending: false);
  }

  @override
  AppLockState build() => const AppLockState(
    isResolved: true,
    isLocked: false,
    noCredentialNoticePending: true,
  );
}

void main() {
  for (final platform in TargetPlatform.values.where(
    (platform) => platform != TargetPlatform.android,
  )) {
    test('$platform uses unavailable without creating a viewer', () {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var creates = 0;
      final container = ProviderContainer(
        overrides: [
          desktopViewerFactoryProvider.overrideWithValue((_, _) {
            creates++;
            return Viewer();
          }),
        ],
      );
      addTearDown(container.dispose);
      expect(
        container.read(
          desktopViewerProvider(const DesktopHelpTarget('gw-a', 'help')),
        ),
        isNull,
      );
      expect(creates, 0);
      expect(logs.join(), contains('errorCode=desktop_admission_blocked'));
      expect(logs.join(), contains('reason=viewer_unavailable'));
    });
  }

  test(
    'unlock retires locked state without restoring pixels or control',
    () async {
      final viewer = Viewer();
      final container = ProviderContainer(
        overrides: [
          appLockServiceProvider.overrideWith(Lock.new),
          desktopViewerFactoryProvider.overrideWithValue((_, _) => viewer),
        ],
      );
      addTearDown(container.dispose);
      const target = DesktopHelpTarget('gw-a', 'help');
      final subscription = container.listen(
        desktopViewerProvider(target),
        (_, _) {},
      );
      addTearDown(subscription.close);
      final lock = container.read(appLockServiceProvider.notifier) as Lock;
      expect(subscription.read(), same(viewer));
      expect(viewer.state, DesktopViewerState.locked);
      lock.setLocked(false);
      await container.pump();
      expect(viewer.state, DesktopViewerState.paused);
      viewer.set(DesktopViewerState.control);
      final generation = viewer.surfaceGeneration;
      lock.setLocked(true);
      await container.pump();
      expect(viewer.state, DesktopViewerState.locked);
      expect(viewer.surfaceGeneration, isNot(same(generation)));
      lock.setLocked(false);
      await container.pump();
      expect(viewer.state, DesktopViewerState.paused);
      expect(viewer.canHandBack, isFalse);
      expect(subscription.read(), same(viewer));
      // Unrelated lock metadata must not suspend a recovered viewer.
      viewer.set(DesktopViewerState.watch);
      lock.setLocked(false);
      await container.pump();
      expect(viewer.state, DesktopViewerState.watch);
    },
  );

  test('production wrapper records unlock recovery in exported logs', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final viewer = DeferredDesktopViewer(() async => Viewer());
    final container = ProviderContainer(
      overrides: [
        appLockServiceProvider.overrideWith(Lock.new),
        desktopViewerFactoryProvider.overrideWithValue((_, _) => viewer),
      ],
    );
    addTearDown(container.dispose);
    container.listen(
      desktopViewerProvider(const DesktopHelpTarget('gw-a', 'help')),
      (_, _) {},
    );
    (container.read(appLockServiceProvider.notifier) as Lock).setLocked(false);
    await container.pump();
    expect(viewer.state, DesktopViewerState.paused);
    expect(logs.join(), contains('event=agent.desktop_state.observed'));
    expect(logs.join(), contains('state=locked'));
    expect(logs.join(), contains('state=paused'));
  });

  test('production factory admits keys asynchronously before any pixels', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final factory = container.read(desktopViewerFactoryProvider);
    expect(factory, isNotNull);
    final viewer = factory!(
      const DesktopHelpTarget('gw-a', 'help'),
      () => true,
    );
    addTearDown(viewer.dispose);
    expect(viewer.state, DesktopViewerState.disconnected);
    expect(viewer.canHandBack, isFalse);
  });

  test(
    'missing or failed factory renders unavailable with a diagnostic event',
    () {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final missing = ProviderContainer(
        overrides: [desktopViewerFactoryProvider.overrideWithValue(null)],
      );
      addTearDown(missing.dispose);
      expect(
        missing.read(
          desktopViewerProvider(const DesktopHelpTarget('gw-a', 'help')),
        ),
        isNull,
      );
      final failed = ProviderContainer(
        overrides: [
          desktopViewerFactoryProvider.overrideWithValue((_, _) {
            throw StateError('private_reason');
          }),
        ],
      );
      addTearDown(failed.dispose);
      expect(
        failed.read(
          desktopViewerProvider(const DesktopHelpTarget('gw-a', 'help')),
        ),
        isNull,
      );
      expect(logs.join(), contains('operation=viewer_factory'));
      expect(logs.join(), contains('errorCode=desktop_admission_blocked'));
      expect(logs.join(), isNot(contains('private_reason')));
    },
  );
  test(
    'unresolved lock notice prevents viewer admission even with a disabled PIN',
    () {
      final viewer = Viewer();
      final container = ProviderContainer(
        overrides: [
          appLockServiceProvider.overrideWith(Lock.new),
          desktopViewerFactoryProvider.overrideWithValue((_, unlocked) {
            expect(unlocked(), isFalse);
            return viewer;
          }),
        ],
      );
      addTearDown(container.dispose);
      container.read(
        desktopViewerProvider(const DesktopHelpTarget('gw-a', 'help')),
      );
      expect(viewer.state, DesktopViewerState.locked);
    },
  );
}
