// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_conflicts_screen.dart';

import '../../helpers/design_golden_harness.dart';

class _MockController extends Mock implements SettingsSyncController {}

void main() {
  setUpAll(() async {
    final regular = await File(
      '/usr/share/fonts/truetype/noto/NotoSansArabic-Regular.ttf',
    ).readAsBytes();
    final bold = await File(
      '/usr/share/fonts/truetype/noto/NotoSansArabic-Bold.ttf',
    ).readAsBytes();
    for (final family in ['Inter', 'JetBrainsMono', 'InstrumentSerif']) {
      final loader = FontLoader(family)
        ..addFont(Future.value(ByteData.sublistView(regular)))
        ..addFont(Future.value(ByteData.sublistView(bold)));
      await loader.load();
    }
    for (final entry in <String, String>{
      'MaterialIcons': 'fonts/MaterialIcons-Regular.otf',
      'packages/lucide_icons/Lucide': 'packages/lucide_icons/assets/lucide.ttf',
      'packages/phosphor_flutter/PhosphorBold':
          'packages/phosphor_flutter/lib/fonts/Phosphor-Bold.ttf',
      'packages/phosphor_flutter/PhosphorDuotone':
          'packages/phosphor_flutter/lib/fonts/Phosphor-Duotone.ttf',
      'packages/phosphor_flutter/PhosphorFill':
          'packages/phosphor_flutter/lib/fonts/Phosphor-Fill.ttf',
      'packages/phosphor_flutter/PhosphorLight':
          'packages/phosphor_flutter/lib/fonts/Phosphor-Light.ttf',
      'packages/phosphor_flutter/PhosphorRegular':
          'packages/phosphor_flutter/lib/fonts/Phosphor.ttf',
      'packages/phosphor_flutter/PhosphorThin':
          'packages/phosphor_flutter/lib/fonts/Phosphor-Thin.ttf',
    }.entries) {
      final loader = FontLoader(entry.key)
        ..addFont(rootBundle.load(entry.value));
      await loader.load();
    }
  });

  testWidgets('sync conflicts empty RTL phone golden', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    final controller = _MockController();
    when(() => controller.getAllConflicts()).thenAnswer((_) async => []);
    await pumpDesignGolden(
      tester,
      home: Builder(
        builder: (context) => Localizations.override(
          context: context,
          locale: const Locale('ar'),
          child: const Directionality(
            textDirection: TextDirection.rtl,
            child: SyncConflictsScreen(),
          ),
        ),
      ),
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: [settingsSyncControllerProvider.overrideWithValue(controller)],
    );
    await expectLater(
      find.byType(SyncConflictsScreen),
      matchesGoldenFile('goldens/sync_conflicts_empty_light_phone_rtl.png'),
    );
  });
}
