// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/e2e/presentation/widgets/agent_identity_scope.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  testWidgets('offline observation overrides a connected Hermes heading', (
    tester,
  ) async {
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: const Material(
        child: HermesChatHeader(
          title: 'Agent',
          connected: true,
          networkOffline: true,
          availabilityLabel: 'Connected',
        ),
      ),
    );
    expect(
      find.text(lookupAppLocalizations(const Locale('en')).notConnected),
      findsOneWidget,
    );
    expect(find.text('Connected'), findsNothing);
  });
  for (final locale in ['en', 'ru']) {
    for (final brightness in Brightness.values) {
      for (final width in [360, 1280]) {
        testWidgets('mode headers ${locale}_${brightness.name}_$width', (
          tester,
        ) async {
          tester.view.physicalSize = Size(width.toDouble(), 420);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          await pumpDesignGolden(
            tester,
            locale: Locale(locale),
            brightness: brightness,
            formFactor: width == 360
                ? DesignGoldenFormFactor.mobile
                : DesignGoldenFormFactor.desktop,
            home: Builder(
              builder: (context) {
                final l = AppLocalizations.of(context)!;
                return Material(
                  color: context.chroma.canvas,
                  child: Column(
                    children: [
                      for (final (mode, connected, compact) in [
                        ('simple', true, false),
                        ('simple', false, false),
                        ('encrypted', true, false),
                        ('legacy', false, false),
                        ('unknown', null, false),
                        ('approval', false, false),
                        ('simple', true, true),
                      ])
                        MediaQuery(
                          data: MediaQuery.of(context).copyWith(
                            textScaler: TextScaler.linear(compact ? 2 : 1),
                          ),
                          child: AgentIdentityScope(
                            name: 'Hermes',
                            profile: mode == 'approval'
                                ? const AgentProfile(
                                    engine: AgentEngineKind.openclaw,
                                    state: AgentProfileState.approvalRequired,
                                    approvalRequestId: 'request',
                                    capabilities: AgentCapabilities.openclaw,
                                  )
                                : AgentProfile.hermesDefaults,
                            child: HermesChatHeader(
                              title: connected == true
                                  ? (locale == 'ru'
                                        ? 'План поездки в Сплит на выходные'
                                        : 'Weekend trip plan for Split')
                                  : (locale == 'ru'
                                        ? 'Сравнение тарифов на электричество за последние три года'
                                        : 'Comparing electricity tariffs over the last three years'),
                              connected: connected,
                              modeLabel: mode == 'simple' || mode == 'approval'
                                  ? l.hermesSimpleModeSheetTitle
                                  : null,
                              privacyIndicator:
                                  mode == 'encrypted' || mode == 'legacy'
                                  ? Icon(
                                      mode == 'encrypted'
                                          ? AppIcons.lock
                                          : AppIcons.history,
                                    )
                                  : null,
                              onBack: width == 360 ? () {} : null,
                              onControlSelected: (_) {},
                            ),
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          );
          final semantics = tester.ensureSemantics();
          final title = find.byType(HermesChatHeader).last;
          expect(
            find.descendant(
              of: title,
              matching: find.byWidgetPredicate(
                (w) =>
                    w is Semantics &&
                    w.properties.value?.contains(
                          locale == 'ru' ? 'Простой режим' : 'Simple mode',
                        ) ==
                        true,
              ),
            ),
            findsOneWidget,
          );
          await expectLater(
            find.byType(Column).first,
            matchesGoldenFile(
              'goldens/modes_headers_${locale}_${brightness.name}_$width.png',
            ),
          );
          expect(tester.takeException(), isNull);
          semantics.dispose();
        });
      }
    }
  }
}
