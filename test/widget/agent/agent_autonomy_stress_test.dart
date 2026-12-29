// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/agent/data/providers/agent_chat_settings_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_autonomy_selector.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_autonomy_sheet.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/agent_autonomy_chip.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pixel_meter.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

class _DefaultAgentSettings extends AgentChatSettingsNotifier {
  @override
  AgentChatSettings build() => AgentChatSettings.defaults();
}

/// Long-locale, large-text stress for every autonomy surface: German at 2x on
/// a narrow phone must lay out without overflow.
void main() {
  Future<void> pump(
    WidgetTester tester,
    Widget child, {
    List<dynamic> overrides = const [],
  }) async {
    tester.view.physicalSize = const Size(360, 780) * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          agentChatSettingsProvider.overrideWith(_DefaultAgentSettings.new),
          ...overrides.cast(),
        ],
        child: MaterialApp(
          locale: const Locale('de'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          theme: AppTheme.fromSeed(AccentPresets.defaultSeed, Brightness.light),
          builder: (context, app) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(2),
              disableAnimations: true,
            ),
            child: app!,
          ),
          home: Scaffold(body: child),
        ),
      ),
    );
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 1));
    }
  }

  setUpAll(loadDesignGoldenFonts);

  testWidgets('runtime default card points to Agent settings', (tester) async {
    await pump(
      tester,
      SingleChildScrollView(
        child: AgentAutonomySelector(
          value: null,
          allowDefault: true,
          runtimeV2: true,
          onChanged: (_) {},
        ),
      ),
    );
    expect(find.textContaining('Einstellungen →'), findsOneWidget);
  });

  testWidgets('selector fits German at 2x text', (tester) async {
    await pump(
      tester,
      SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: AgentAutonomySelector(
          value: AgentAutonomyMode.fullyAutonomous,
          allowDefault: true,
          onChanged: (_) {},
        ),
      ),
    );
    expect(find.text('Vollautonom'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('autonomy meter follows all three permission modes', (
    tester,
  ) async {
    for (final (mode, filled) in [
      (AgentAutonomyMode.askEveryTime, 1),
      (AgentAutonomyMode.semiAutonomous, 2),
      (AgentAutonomyMode.fullyAutonomous, 3),
    ]) {
      await pump(
        tester,
        SingleChildScrollView(
          child: AgentAutonomySelector(value: mode, onChanged: (_) {}),
        ),
      );
      expect(
        tester.widget<SegmentMeter>(find.byType(SegmentMeter)).filled,
        filled,
      );
    }
  });

  testWidgets('composer sheet fits German at 2x text', (tester) async {
    await pump(
      tester,
      const SingleChildScrollView(
        child: AgentAutonomySheet(conversationId: null),
      ),
    );
    expect(find.text('Dieser Chat: Teilautonom'), findsOneWidget);
    expect(find.text('Einstellungen → Agent'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('composer chip drops its label instead of overflowing', (
    tester,
  ) async {
    await initTestPreferences(values: {'helper_transcription_enabled': false});
    final setup = createTestOverrides();
    addTearDown(setup.db.close);
    await pump(
      tester,
      const Align(
        alignment: Alignment.bottomCenter,
        child: SizedBox(
          width: 100,
          child: AgentAutonomyChip(conversationId: null),
        ),
      ),
      overrides: [...setup.overrides],
    );
    // Too narrow for the label: the pill keeps its icon and full semantics
    // instead of showing a truncated fragment.
    expect(find.text('Teilautonom'), findsNothing);
    expect(
      find.bySemanticsLabel('Agentenberechtigungen: Teilautonom'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
}
