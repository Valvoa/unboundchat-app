// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart' show StateProvider;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/account_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/subscription/data/providers/device_management_provider.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUp(initTestPreferences);

  for (final state in <AsyncValue<List<DeviceInfo>>>[
    const AsyncLoading(),
    AsyncError(StateError('list unavailable'), StackTrace.empty),
    const AsyncData([]),
  ]) {
    testWidgets('Devices stays reachable while list is $state', (tester) async {
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            isSyncAuthenticatedProvider.overrideWithValue(true),
            userDevicesProvider.overrideWithValue(state),
          ],
          child: const AccountSection(),
        ),
      );
      await pumpFrames(tester);
      expect(find.text('Devices'), findsOneWidget);
      final row = tester.widget<SettingsRow>(
        find.ancestor(
          of: find.text('Devices'),
          matching: find.byType(SettingsRow),
        ),
      );
      expect(row.onTap, isNotNull);
      expect(
        row.subtitle,
        state.when(
          loading: () => 'Loading...',
          error: (_, _) => 'Failed to load devices',
          data: (_) => 'Devices signed in: 0',
        ),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final brightness in Brightness.values) {
    for (final size in [
      const Size(412, 892),
      const Size(900, 700),
      const Size(1280, 800),
    ]) {
      testWidgets('Devices fits large text in $brightness at $size', (
        tester,
      ) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        final seed =
            AccentPresets.all[brightness == Brightness.light ? 6 : 5].color;
        await tester.pumpWidget(
          createTestApp(
            theme: AppTheme.fromSeed(seed, brightness),
            overrides: [
              ...overrides,
              isSyncAuthenticatedProvider.overrideWithValue(true),
              userDevicesProvider.overrideWithValue(const AsyncData([])),
            ],
            child: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(3),
                  disableAnimations: true,
                ),
                child: const Scaffold(
                  body: SingleChildScrollView(child: AccountSection()),
                ),
              ),
            ),
          ),
        );
        await pumpFrames(tester);
        expect(find.text('Devices'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }

  testWidgets('signing out hides Devices and stops watching the list', (
    tester,
  ) async {
    final signedIn = StateProvider((_) => true);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          isSyncAuthenticatedProvider.overrideWith(
            (ref) => ref.watch(signedIn),
          ),
          userDevicesProvider.overrideWithValue(const AsyncData([])),
        ],
        child: const AccountSection(),
      ),
    );
    await pumpFrames(tester);
    expect(find.text('Devices'), findsOneWidget);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(AccountSection)),
    );
    container.read(signedIn.notifier).state = false;
    await tester.pump();
    expect(find.text('Devices'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
