// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/settings/dev_mode_provider.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/update/update_provider.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

class _SessionDevMode extends DevModeNotifier {
  @override
  bool build() => false;

  @override
  Future<void> setEnabled(bool enabled) async => state = enabled;
}

void main() {
  testWidgets('each seventh version tap confirms Developer mode', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final host = GlobalKey<PixelFxHostState>();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          isAppLockedProvider.overrideWithValue(false),
          devModeProvider.overrideWith(_SessionDevMode.new),
          isDebugBuildProvider.overrideWithValue(false),
          appVersionProvider.overrideWith((_) async => '1.0.0+1'),
          autoUpdateCheckProvider.overrideWith((_) async {}),
        ],
        child: PixelFxHost(
          key: host,
          child: const Scaffold(
            body: SingleChildScrollView(child: AboutSection()),
          ),
        ),
      ),
    );
    await tester.pump();
    final version = find.textContaining('1.0.0+1');
    final container = ProviderScope.containerOf(tester.element(version));
    for (var i = 0; i < 6; i++) {
      await tester.tap(version);
      await tester.pump();
      if (i >= 3) expect(find.textContaining('taps remaining'), findsOneWidget);
    }
    await tester.tap(version);
    await tester.pump();
    expect(container.read(devModeProvider), isTrue);
    expect(find.text('Developer mode enabled'), findsOneWidget);
    expect(host.currentState!.debugParticleCount, 60);

    await container.read(devModeProvider.notifier).setEnabled(false);
    await tester.pump();
    for (var i = 0; i < 7; i++) {
      await tester.tap(version);
      await tester.pump();
    }
    expect(container.read(devModeProvider), isTrue);
    expect(find.text('Developer mode enabled'), findsOneWidget);
  });
}
