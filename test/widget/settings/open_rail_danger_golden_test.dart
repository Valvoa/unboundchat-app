// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/danger_zone_section.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets(
        'delete all dialog ${brightness.name} ${formFactor.name} golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              isSyncAuthenticatedProvider.overrideWithValue(false),
              syncAuthStateProvider.overrideWith(
                (_) => Stream.value(SyncAuthState.unauthenticated),
              ),
            ],
            home: Scaffold(
              body: ListView(children: const [DangerZoneSection()]),
            ),
          );
          await tester.tap(find.text('Delete Ordinary Chats'));
          await tester.pump();
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile(
              'goldens/delete_all_dialog_${brightness.name}_${formFactor.name}.png',
            ),
          );
        },
      );
    }
  }

  testWidgets('delete all dialog fits a 320 logical pixel phone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: [
        isSyncAuthenticatedProvider.overrideWithValue(false),
        syncAuthStateProvider.overrideWith(
          (_) => Stream.value(SyncAuthState.unauthenticated),
        ),
      ],
      home: Scaffold(body: ListView(children: const [DangerZoneSection()])),
    );
    await tester.tap(find.text('Delete Ordinary Chats'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/delete_all_dialog_light_320.png'),
    );
  });
}
