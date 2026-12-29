// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/hermes/hermes_model_access_summary.dart';
import 'package:unboundchat/features/hermes/agent_display_name_provider.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_command_block.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_enrollment_panel.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_gateway_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_scaffold.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/wait_indicator.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/history_import_fake.dart';
import 'package:unboundchat/features/e2e/data/history_import_provider.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await initTestPreferences();
  });
  for (final locale in ['en', 'ru']) {
    for (final brightness in Brightness.values) {
      for (final width in [360, 1280]) {
        final form = width == 360
            ? DesignGoldenFormFactor.mobile
            : DesignGoldenFormFactor.desktop;
        final suffix = '${locale}_${brightness.name}_$width';
        testWidgets('mode choices $suffix', (tester) async {
          final semantics = tester.ensureSemantics();
          tester.view.physicalSize = Size(width.toDouble(), 1100);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          await pumpDesignGolden(
            tester,
            locale: Locale(locale),
            brightness: brightness,
            formFactor: form,
            tickerModeEnabled: true,
            overrides: [
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(const ChatEngineCatalog(agents: [])),
              ),
              visibleConversationListViewProvider.overrideWithValue(
                const AsyncData([]),
              ),
              hermesHistoryImportPortProvider.overrideWithValue(FakeHistory()),
              // Connected snapshots require a successful connector observation.
              agentReachabilityProbeProvider.overrideWithValue((_) async {}),
              addCodeAvailabilityProvider.overrideWith((_, _) async => false),
              byocEntryPinsProvider.overrideWithValue(
                ByocReleasePins(
                  connectorVersion: '0.3.5',
                  connectorSha256: 'a' * 64,
                  hermesCommit: 'b' * 40,
                ),
              ),
              agentDisplayNamesProvider.overrideWithValue({
                'home': locale == 'ru' ? 'Домашний сервер' : 'Home server',
              }),
              hermesModelAccessSummaryProvider(
                'home',
              ).overrideWithValue(const HermesModelAccessReady('OpenRouter')),
              hermesManagementNowProvider.overrideWithValue(
                () => DateTime.utc(2026, 9, 7, 12),
              ),
              e2ePushRegistrationProvider.overrideWithValue(null),
              hermesE2eGatewaysProvider.overrideWith(
                (_) async => {
                  'home': <String, dynamic>{'routing': 'hosted'},
                },
              ),
              cachedAgentProfilesProvider.overrideWithValue(const {}),
              e2eUsableGatewayIdsProvider.overrideWithValue(const {'home'}),
              hermesManagementAccessProvider.overrideWithValue(
                HermesManagementAccess.ready,
              ),
              hermesManagementRemoteRepositoryProvider.overrideWithValue(
                _Remote(),
              ),
              hermesCachedManagementTopologyProvider.overrideWith(
                (_) => Stream.value(HermesCachedManagementTopology(const [])),
              ),
            ],
            home: Navigator(
              onGenerateInitialRoutes: (_, _) => [
                MaterialPageRoute<void>(builder: (_) => const SizedBox()),
                MaterialPageRoute<void>(
                  builder: (_) => const HermesManagementScreen(),
                ),
              ],
              onGenerateRoute: (_) => MaterialPageRoute<void>(
                builder: (_) => const HermesManagementScreen(),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(
            find.text(
              locale == 'ru'
                  ? 'Серверы UnboundChat не могут читать ваши чаты.'
                  : "UnboundChat's servers can't read your chats.",
            ),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('hermes-encrypted-mode-home')),
            findsOneWidget,
          );
          final mode = tester.getSemantics(
            find.byKey(const ValueKey('hermes-encrypted-mode-home')),
          );
          expect(mode.flagsCollection.isButton, isFalse);
          expect(
            mode.label,
            contains(
              locale == 'ru'
                  ? 'Серверы UnboundChat не могут читать чаты с этим агентом.'
                  : "UnboundChat's servers can't read chats with this agent.",
            ),
          );
          await expectLater(
            find.byType(HermesManagementScreen),
            matchesGoldenFile('goldens/modes_choices_$suffix.png'),
          );
          await tester.tap(find.byKey(const ValueKey('hermes-simple-choice')));
          await tester.pump();
          await expectLater(
            find.byType(HermesManagementScreen),
            matchesGoldenFile('goldens/modes_open_$suffix.png'),
          );
          semantics.dispose();
        });
        testWidgets('signed-out Simple panel $suffix', (tester) async {
          tester.view.physicalSize = Size(width.toDouble(), 1100);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          // The harness identity is a guest: nobody is signed in.
          await pumpDesignGolden(
            tester,
            locale: Locale(locale),
            brightness: brightness,
            formFactor: form,
            tickerModeEnabled: true,
            overrides: [
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(const ChatEngineCatalog(agents: [])),
              ),
              visibleConversationListViewProvider.overrideWithValue(
                const AsyncData([]),
              ),
              hermesHistoryImportPortProvider.overrideWithValue(FakeHistory()),
              agentReachabilityProbeProvider.overrideWithValue((_) async {}),
              addCodeAvailabilityProvider.overrideWith((_, _) async => false),
              byocEntryPinsProvider.overrideWithValue(
                ByocReleasePins(
                  connectorVersion: '0.3.5',
                  connectorSha256: 'a' * 64,
                  hermesCommit: 'b' * 40,
                ),
              ),
              e2ePushRegistrationProvider.overrideWithValue(null),
              hermesE2eGatewaysProvider.overrideWith((_) async => {}),
              cachedAgentProfilesProvider.overrideWithValue(const {}),
              e2eUsableGatewayIdsProvider.overrideWithValue(const {}),
              hermesManagementAccessProvider.overrideWithValue(
                HermesManagementAccess.signedOut,
              ),
              hermesManagementRemoteRepositoryProvider.overrideWithValue(
                _Remote(),
              ),
              hermesCachedManagementTopologyProvider.overrideWith(
                (_) => Stream.value(HermesCachedManagementTopology(const [])),
              ),
            ],
            home: Navigator(
              onGenerateInitialRoutes: (_, _) => [
                MaterialPageRoute<void>(builder: (_) => const SizedBox()),
                MaterialPageRoute<void>(
                  builder: (_) => const HermesManagementScreen(),
                ),
              ],
              onGenerateRoute: (_) => MaterialPageRoute<void>(
                builder: (_) => const HermesManagementScreen(),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('hermes-simple-choice')));
          await tester.pump();
          expect(
            find.text(
              locale == 'ru'
                  ? 'Чтобы создать код, войдите в свой аккаунт.'
                  : 'Sign in to your own account to create a code.',
            ),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('hermes-enrollment-sign-in')),
            findsOneWidget,
          );
          await expectLater(
            find.byType(HermesManagementScreen),
            matchesGoldenFile('goldens/modes_signed_out_$suffix.png'),
          );
          expect(tester.takeException(), isNull);
        });
        testWidgets('mode cards and enrollment states $suffix', (tester) async {
          tester.view.physicalSize = Size(width.toDouble(), 2000);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          await pumpDesignGolden(
            tester,
            locale: Locale(locale),
            brightness: brightness,
            formFactor: form,
            overrides: [
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(const ChatEngineCatalog(agents: [])),
              ),
              visibleConversationListViewProvider.overrideWithValue(
                const AsyncData([]),
              ),
              cachedAgentProfilesProvider.overrideWithValue(const {}),
            ],
            home: SettingsScaffold(
              title: locale == 'ru' ? 'Агенты' : 'Agents',
              ambient: false,
              child: ListView(
                children: [
                  for (final (id, offer, replaced) in [
                    ('simple', true, false),
                    ('replaced', false, true),
                    ('no-offer', false, false),
                  ])
                    HermesGatewaySection(
                      gateway: HermesManagementGatewayRow(
                        gatewayId: id,
                        availability:
                            HermesManagementGatewayAvailability.available,
                        connected: true,
                        serverCreatedAt: null,
                        recoveryBlocked: false,
                        channels: const [],
                      ),
                      label: id == 'simple'
                          ? (locale == 'ru'
                                ? 'Raspberry Pi в кладовке у входной двери'
                                : 'Raspberry Pi in the hallway closet by the door')
                          : 'Home server',
                      freshness: HermesTopologyFreshness.coldLocal,
                      enabled: true,
                      busy: false,
                      offerEncryption: offer,
                      replaced: replaced,
                      onRevokeGateway: () {},
                    ),
                  const SizedBox(height: AppSpacing.m),
                  for (final (enrollment, issuing) in [
                    (
                      HermesEnrollmentState.expired(
                        expiresAt: DateTime.utc(2026),
                      ),
                      false,
                    ),
                    (const HermesEnrollmentState.issuanceUnknown(), false),
                    (const HermesEnrollmentState.none(), true),
                  ]) ...[
                    HermesEnrollmentPanel(
                      state: HermesManagementState(
                        access: HermesManagementAccess.ready,
                        freshness: HermesTopologyFreshness.none,
                        gateways: const [],
                        activeOperation: issuing
                            ? HermesManagementOperation.issueEnrollmentCode
                            : null,
                        activeTarget: null,
                        enrollment: enrollment,
                        lastResult: null,
                        lastSuccessfulRemoteObservationTime: null,
                      ),
                      managementEnabled: true,
                      onIssueEnrollmentCode: () {},
                    ),
                    const SizedBox(height: AppSpacing.m),
                  ],
                ],
              ),
            ),
          );
          await expectLater(
            find.byType(SettingsScaffold),
            matchesGoldenFile('goldens/modes_states_$suffix.png'),
          );
          expect(
            find.text(
              locale == 'ru'
                  ? 'Тогда серверы UnboundChat не смогут читать ваши чаты.'
                  : "Then UnboundChat's servers can't read your chats.",
            ),
            findsOneWidget,
          );
          expect(find.byIcon(AppIcons.cloud), findsWidgets);
          expect(tester.takeException(), isNull);
        });
        testWidgets('active Simple setup $suffix', (tester) async {
          tester.view.physicalSize = Size(width.toDouble(), 1200);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          await pumpDesignGolden(
            tester,
            locale: Locale(locale),
            brightness: brightness,
            formFactor: form,
            overrides: [
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(const ChatEngineCatalog(agents: [])),
              ),
              hermesManagementNowProvider.overrideWithValue(
                () => DateTime.utc(2026, 9, 7, 12),
              ),
              hermesManagementRelayBaseUriProvider.overrideWithValue(
                Uri.parse('https://relay.example.test'),
              ),
            ],
            home: SettingsScaffold(
              title: locale == 'ru' ? 'Агенты' : 'Agents',
              ambient: false,
              child: ListView(
                children: [
                  HermesEnrollmentPanel(
                    state: HermesManagementState(
                      access: HermesManagementAccess.ready,
                      freshness: HermesTopologyFreshness.none,
                      gateways: const [],
                      activeOperation: null,
                      activeTarget: null,
                      enrollment: HermesEnrollmentState.active(
                        code: 'test-enrollment-code',
                        expiresAt: DateTime.utc(2026, 9, 7, 12, 10),
                      ),
                      lastResult: null,
                      lastSuccessfulRemoteObservationTime: null,
                    ),
                    managementEnabled: true,
                    onIssueEnrollmentCode: () {},
                  ),
                ],
              ),
            ),
          );
          await expectLater(
            find.byType(SettingsScaffold),
            matchesGoldenFile('goldens/modes_active_$suffix.png'),
          );
          expect(tester.takeException(), isNull);
        });
        // Every locale's layout is measured below, so English is enough.
        if (locale == 'en') {
          for (final (name, enrollment) in [
            ('enrolled', const HermesEnrollmentState.enrolled()),
            ('connected', const HermesEnrollmentState.connected()),
          ]) {
            testWidgets('$name Simple setup $suffix', (tester) async {
              tester.view.physicalSize = Size(width.toDouble(), 1200);
              tester.view.devicePixelRatio = 1;
              addTearDown(tester.view.reset);
              await pumpDesignGolden(
                tester,
                locale: Locale(locale),
                brightness: brightness,
                formFactor: form,
                overrides: [
                  chatEngineCatalogProvider.overrideWith(
                    (_) => Stream.value(const ChatEngineCatalog(agents: [])),
                  ),
                  hermesManagementNowProvider.overrideWithValue(
                    () => DateTime.utc(2026, 9, 7, 12),
                  ),
                  hermesManagementRelayBaseUriProvider.overrideWithValue(
                    Uri.parse('https://relay.example.test'),
                  ),
                ],
                home: SettingsScaffold(
                  title: 'Agents',
                  ambient: false,
                  child: ListView(
                    children: [
                      HermesEnrollmentPanel(
                        state: HermesManagementState(
                          access: HermesManagementAccess.ready,
                          freshness: HermesTopologyFreshness.freshRemote,
                          gateways: const [],
                          activeOperation: null,
                          activeTarget: null,
                          enrollment: enrollment,
                          lastResult: null,
                          lastSuccessfulRemoteObservationTime: null,
                        ),
                        managementEnabled: true,
                        onIssueEnrollmentCode: () {},
                      ),
                    ],
                  ),
                ),
              );
              final connected = name == 'connected';
              expect(
                find.byKey(const ValueKey('hermes-enrollment-connected')),
                connected ? findsOneWidget : findsNothing,
              );
              expect(
                find.byKey(const ValueKey('hermes-close-setup')),
                findsOneWidget,
              );
              expect(
                find.byKey(const ValueKey('hermes-enrollment-countdown')),
                findsNothing,
              );
              expect(
                find.byKey(const ValueKey('hermes-issue-enrollment-code')),
                findsNothing,
              );
              for (final key in [
                'hermes-pairing-joined',
                'hermes-restart-chat',
                'hermes-restart-computer',
                'hermes-pairing-after-restart',
                'hermes-pairing-agent-error',
              ]) {
                expect(
                  find.byKey(ValueKey(key)),
                  connected ? findsNothing : findsOneWidget,
                );
              }
              for (final old in [
                'Short-lived enrollment code',
                'Waiting',
                'Run this in POSIX shell or PowerShell',
              ]) {
                expect(find.text(old), findsNothing);
              }
              await expectLater(
                find.byType(SettingsScaffold),
                matchesGoldenFile('goldens/modes_${name}_$suffix.png'),
              );
              expect(tester.takeException(), isNull);
            });
          }
        }
      }
    }
  }

  // Layout only: the owner reviews the pictures of this route separately.
  const layouts = [
    ('en', Size(360, 780), 1.0, true),
    ('ru', Size(360, 780), 1.0, false),
    ('de', Size(360, 780), 1.0, false),
    ('de', Size(320, 680), 1.0, false),
    ('en', Size(320, 680), 2.0, false),
    ('ru', Size(320, 680), 2.0, false),
    ('de', Size(320, 680), 2.0, false),
    ('uk', Size(320, 680), 2.0, false),
    ('ar', Size(320, 680), 2.0, false),
  ];
  for (final (locale, size, scale, oneLine) in layouts) {
    testWidgets('code without a command fits $locale '
        '${size.width.toInt()} at $scale', (tester) async {
      final semantics = tester.ensureSemantics();
      var remaining = const Duration(minutes: 14, seconds: 44);
      await _pumpActiveCode(
        tester,
        locale: locale,
        size: size,
        scale: scale,
        relay: null,
        remaining: () => remaining,
      );
      final l10n = lookupAppLocalizations(Locale(locale));
      final heading = find.text(l10n.hermesPairingCodeLabel);
      final copy = find.widgetWithText(TextButton, l10n.copy);
      final waiting = find.text(l10n.hermesPairingWaiting);
      final indicator = find.byType(PixelHopIndicator);
      final countdown = find.byKey(
        const ValueKey('hermes-enrollment-countdown'),
      );
      final warning = find.text(l10n.hermesCommandUnavailable);
      List<Rect> layout() => [
        for (final part in [heading, copy, waiting, indicator, warning])
          tester.getRect(part),
      ];

      expect(find.text(' · '), oneLine ? findsOneWidget : findsNothing);
      for (final text in [heading, waiting]) {
        _expectWholeWords(tester, text);
      }
      expect(tester.getSize(copy).height, greaterThanOrEqualTo(44));
      expect(
        tester.getSemantics(copy),
        isSemantics(label: l10n.copy, isButton: true, hasTapAction: true),
      );
      final spoken = tester.getSemantics(countdown);
      expect(
        l10n.hermesPairingWaiting.allMatches(spoken.label),
        hasLength(1),
        reason: 'the label is read once',
      );
      expect(spoken.label, contains(l10n.hermesEnrollmentExpiresIn('14:44')));
      expect(spoken.flagsCollection.isLiveRegion, isFalse);

      final rtl = locale == 'ar';
      final panel = tester.getRect(
        find.byKey(const ValueKey('hermes-enrollment-panel')),
      );
      expect(
        tester.getCenter(indicator).dx,
        rtl
            ? greaterThan(tester.getCenter(waiting).dx)
            : lessThan(tester.getCenter(waiting).dx),
      );
      final code = tester.getRect(find.byType(SelectableText));
      expect(
        rtl ? tester.getRect(copy).left : tester.getRect(copy).right,
        moreOrLessEquals(rtl ? code.left : code.right, epsilon: 1),
      );

      final before = layout();
      final countdownBefore = tester.getRect(countdown);
      expect(
        tester.widget<Text>(countdown).data,
        l10n.hermesEnrollmentExpiresIn('14:44'),
      );
      final parts = [...before, countdownBefore];
      for (final (time, next) in [
        ('10:00', const Duration(minutes: 10)),
        ('1:23', const Duration(minutes: 1, seconds: 23)),
      ]) {
        remaining = next;
        await tester.pump(const Duration(seconds: 1));
        expect(
          tester.widget<Text>(countdown).data,
          l10n.hermesEnrollmentExpiresIn(time),
        );
        final countdownAfter = tester.getRect(countdown);
        expect(layout(), before, reason: time);
        expect(countdownAfter.top, countdownBefore.top);
        expect(countdownAfter.height, countdownBefore.height);
        parts.add(countdownAfter);
      }
      for (final rect in parts) {
        expect(rect.isEmpty, isFalse);
        expect(panel.contains(rect.topLeft), isTrue);
        expect(panel.contains(rect.bottomRight), isTrue);
      }
      if (!oneLine) {
        expect(
          countdownBefore.top,
          tester.getRect(waiting).bottom + AppSpacing.xs,
        );
      }
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });
  }

  for (final (locale, size, scale, _) in layouts) {
    testWidgets('one agent message fits $locale '
        '${size.width.toInt()} at $scale', (tester) async {
      final semantics = tester.ensureSemantics();
      var remaining = const Duration(minutes: 14, seconds: 44);
      await _pumpActiveCode(
        tester,
        locale: locale,
        size: size,
        scale: scale,
        relay: Uri.parse('https://relay.example.test'),
        remaining: () => remaining,
      );
      final l10n = lookupAppLocalizations(Locale(locale));
      final panel = find.byKey(const ValueKey('hermes-enrollment-panel'));
      final message = find.byKey(const ValueKey('hermes-pairing-message'));
      final messageText = find.descendant(
        of: message,
        matching: find.byType(SelectableText),
      );
      final heading = find.text(l10n.hermesPairingMessageLabel);
      final waiting = find.text(l10n.hermesPairingWaiting);
      final countdown = find.byKey(
        const ValueKey('hermes-enrollment-countdown'),
      );
      final copy = find.descendant(
        of: panel,
        matching: find.byType(TextButton),
      );

      expect(copy, findsOneWidget);
      expect(find.descendant(of: message, matching: copy), findsOneWidget);
      await tester.ensureVisible(copy);
      await tester.pump();
      expect(tester.getSize(copy).height, greaterThanOrEqualTo(44));
      expect(
        find.semantics.byLabel(l10n.hermesPairingCopyMessageSemantics),
        findsOne,
      );
      expect(
        tester.getSemantics(copy),
        isSemantics(
          label: l10n.hermesPairingCopyMessageSemantics,
          isButton: true,
          hasTapAction: true,
        ),
      );
      for (final text in [
        find.text(l10n.hermesPairingCodeLabel),
        heading,
        waiting,
      ]) {
        _expectWholeWords(tester, text);
      }
      final afterSend = tester.widget<Text>(
        find.byKey(const ValueKey('hermes-pairing-after-send')),
      );
      expect(
        '/${String.fromCharCode(0x2060)}restart'.allMatches(afterSend.data!),
        hasLength(1),
        reason: 'the command stays on one line',
      );
      expect(
        afterSend.semanticsLabel,
        l10n.hermesPairingAfterSend('hermes gateway restart'),
      );
      expect(afterSend.semanticsLabel, contains('/restart'));

      final button = tester.getRect(copy);
      final text = tester.getRect(messageText);
      final rtl = locale == 'ar';
      expect(
        rtl ? button.left : button.right,
        moreOrLessEquals(rtl ? text.left : text.right, epsilon: 1),
      );
      expect(button.overlaps(tester.getRect(heading)), isFalse);
      if (locale == 'en' && scale == 2) {
        expect(
          button.top,
          greaterThanOrEqualTo(tester.getRect(heading).bottom),
        );
      }

      final aboveStatus = [
        find.text(l10n.hermesPairingCodeExplain),
        find.byType(HermesCommandBlock).first,
      ];
      final belowStatus = [
        message,
        find.byKey(const ValueKey('hermes-pairing-after-send')),
        find.byKey(const ValueKey('hermes-pairing-terminal-hint')),
        find.byKey(const ValueKey('hermes-tool-progress-tip')),
        find.byKey(const ValueKey('hermes-close-setup')),
      ];
      List<Rect> layout() => [
        for (final part in [
          ...aboveStatus,
          find.byType(PixelHopIndicator),
          waiting,
          copy,
          messageText,
          ...belowStatus,
        ])
          tester.getRect(part),
      ];
      void expectOrder() {
        final bounds = tester.getRect(panel);
        var bottom = bounds.top;
        for (final rect in [
          for (final part in aboveStatus) tester.getRect(part),
          tester.getRect(waiting).expandToInclude(tester.getRect(countdown)),
          for (final part in belowStatus) tester.getRect(part),
        ]) {
          expect(rect.isEmpty, isFalse);
          expect(rect.left, greaterThanOrEqualTo(bounds.left));
          expect(rect.right, lessThanOrEqualTo(bounds.right));
          expect(rect.top, greaterThanOrEqualTo(bottom));
          bottom = rect.bottom;
        }
      }

      final before = layout();
      final countdownBefore = tester.getRect(countdown);
      expectOrder();
      for (final (time, next) in [
        ('10:00', const Duration(minutes: 10)),
        ('1:23', const Duration(minutes: 1, seconds: 23)),
      ]) {
        remaining = next;
        await tester.pump(const Duration(seconds: 1));
        expect(
          tester.widget<Text>(countdown).data,
          l10n.hermesEnrollmentExpiresIn(time),
        );
        expect(layout(), before, reason: time);
        expect(tester.getRect(countdown).top, countdownBefore.top);
        expect(tester.getRect(countdown).height, countdownBefore.height);
        expectOrder();
      }
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });
  }

  for (final (locale, size, scale, _) in layouts) {
    testWidgets('the restart step fits $locale '
        '${size.width.toInt()} at $scale', (tester) async {
      final semantics = tester.ensureSemantics();
      await _pumpSetup(
        tester,
        locale: locale,
        size: size,
        scale: scale,
        relay: null,
        now: () => DateTime.utc(2026, 9, 7, 12),
        enrollment: const HermesEnrollmentState.enrolled(),
      );
      final l10n = lookupAppLocalizations(Locale(locale));
      final rtl = locale == 'ar';
      final panel = find.byKey(const ValueKey('hermes-enrollment-panel'));
      final joined = find.byKey(const ValueKey('hermes-pairing-joined'));
      final waiting = find.text(l10n.hermesPairingWaiting);
      final chat = find.byKey(const ValueKey('hermes-restart-chat'));
      final computer = find.byKey(const ValueKey('hermes-restart-computer'));

      final bounds = tester.getRect(panel);
      var bottom = bounds.top;
      for (final part in [
        joined,
        waiting,
        chat,
        computer,
        find.byKey(const ValueKey('hermes-pairing-after-restart')),
        find.byKey(const ValueKey('hermes-pairing-agent-error')),
        find.byKey(const ValueKey('hermes-tool-progress-tip')),
        find.byKey(const ValueKey('hermes-close-setup')),
      ]) {
        final rect = tester.getRect(part);
        expect(rect.isEmpty, isFalse);
        expect(rect.left, greaterThanOrEqualTo(bounds.left));
        expect(rect.right, lessThanOrEqualTo(bounds.right));
        expect(rect.top, greaterThanOrEqualTo(bottom));
        bottom = rect.bottom;
      }
      expect(bottom, lessThanOrEqualTo(bounds.bottom));
      expect(
        tester.getSemantics(joined),
        isSemantics(label: l10n.hermesPairingJoined, isLiveRegion: true),
      );

      for (final (block, label, command) in [
        (chat, l10n.hermesPairingRestartInChat, '/restart'),
        (
          computer,
          l10n.hermesPairingRestartOnComputer,
          'hermes gateway restart',
        ),
      ]) {
        _expectWholeWords(
          tester,
          find.descendant(of: block, matching: find.text(label)),
        );
        final copy = find.descendant(
          of: block,
          matching: find.byType(TextButton),
        );
        await tester.ensureVisible(copy);
        await tester.pump();
        expect(tester.getSize(copy).height, greaterThanOrEqualTo(44));
        final spoken = '${l10n.copy}: $command';
        expect(find.semantics.byLabel(spoken), findsOne);
        expect(
          tester.getSemantics(copy),
          isSemantics(label: spoken, isButton: true, hasTapAction: true),
        );

        final text = find.descendant(
          of: block,
          matching: find.byType(SelectableText),
        );
        final editable = tester
            .state<EditableTextState>(
              find.descendant(of: text, matching: find.byType(EditableText)),
            )
            .renderEditable;
        expect(editable.textDirection, TextDirection.ltr);
        // Word by word, because the space at a line break hangs past the edge.
        final lines = <double, Rect>{};
        for (final word in RegExp(r'\S+').allMatches(command)) {
          for (final box in editable.getBoxesForSelection(
            TextSelection(baseOffset: word.start, extentOffset: word.end),
          )) {
            final rect = box.toRect();
            lines[box.top] = lines[box.top]?.expandToInclude(rect) ?? rect;
          }
        }
        expect(lines, isNotEmpty);
        for (final line in lines.values) {
          expect(line.left, greaterThanOrEqualTo(0));
          expect(line.right, lessThanOrEqualTo(editable.size.width));
          expect(
            rtl ? line.right : line.left,
            moreOrLessEquals(rtl ? editable.size.width : 0, epsilon: 3),
            reason: 'the command sits at the starting edge',
          );
        }
      }
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });
  }

  for (final locale in ['en', 'ar']) {
    testWidgets('the setting in the tip grows once with the text in $locale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Future<double> drawnHeight(double scale) async {
        await pumpDesignGolden(
          tester,
          locale: Locale(locale),
          brightness: Brightness.light,
          formFactor: DesignGoldenFormFactor.desktop,
          textScale: scale,
          home: Scaffold(
            body: SingleChildScrollView(
              child: _panel(const HermesEnrollmentState.enrolled()),
            ),
          ),
        );
        // Unlike getSize, getRect includes the scaling by the sentence.
        return tester
            .getRect(find.byKey(const ValueKey('hermes-tool-progress-setting')))
            .height;
      }

      final normal = await drawnHeight(1);
      final large = await drawnHeight(2);
      expect(large / normal, moreOrLessEquals(2, epsilon: 0.1));
      expect(tester.takeException(), isNull);
    });
  }

  test('every locale names Close setup for an agent error', () {
    expect(AppLocalizations.supportedLocales, hasLength(31));
    for (final locale in AppLocalizations.supportedLocales) {
      final l10n = lookupAppLocalizations(locale);
      expect(l10n.hermesPairingAgentError.trim(), isNotEmpty);
      expect(
        l10n.hermesPairingAgentError,
        contains(l10n.hermesCloseSetup),
        reason: '$locale',
      );
    }
  });

  test('every locale explains the restart without a command in the text', () {
    final mark = String.fromCharCode(0x200E);
    for (final locale in AppLocalizations.supportedLocales) {
      final l10n = lookupAppLocalizations(locale);
      for (final text in [
        l10n.hermesPairingJoined,
        l10n.hermesPairingRestartInChat,
        l10n.hermesPairingRestartOnComputer,
        l10n.hermesPairingAfterRestart,
      ]) {
        expect(text.trim(), isNotEmpty, reason: '$locale');
        expect(text, isNot(contains('/restart')), reason: '$locale');
        expect(text, isNot(contains('hermes ')), reason: '$locale');
      }
      expect(
        l10n.hermesPairingAfterRestart,
        contains(l10n.hermesRefreshAgents),
        reason: '$locale',
      );
      expect(
        l10n
            .hermesPairingAfterSend('hermes gateway restart')
            .contains('$mark/restart'),
        ['ar', 'fa', 'he'].contains(locale.languageCode),
        reason: '$locale',
      );
    }
  });

  test('every locale keeps the agent commands and the restart apart', () {
    const config = "hermes config set --force test.key 'test-value'";
    const enroll = "hermes gateway enroll --token 'test-enrollment-code'";
    const restart = 'hermes gateway restart';
    expect(AppLocalizations.supportedLocales, hasLength(31));
    for (final locale in AppLocalizations.supportedLocales) {
      final l10n = lookupAppLocalizations(locale);
      final message = l10n.hermesPairingAgentMessage(config, enroll);
      expect(
        message.split('\n').where((line) => line.contains('hermes ')),
        [config, enroll],
        reason: '$locale: each command once, in order, on its own line',
      );
      expect(message, isNot(contains(restart)), reason: '$locale');
      expect(message, isNot(contains('/restart')), reason: '$locale');
      expect(
        message,
        isNot(contains(String.fromCharCode(0x200E))),
        reason: '$locale',
      );

      final afterSend = l10n.hermesPairingAfterSend(restart);
      expect(restart.allMatches(afterSend), hasLength(1), reason: '$locale');
      expect(
        '/restart'.allMatches(afterSend.replaceAll(restart, '')),
        hasLength(1),
        reason: '$locale',
      );
    }
  });
}

/// Pumps the Simple setup panel with an unused code that has [remaining] left.
Future<void> _pumpActiveCode(
  WidgetTester tester, {
  required String locale,
  required Size size,
  required double scale,
  required Uri? relay,
  required Duration Function() remaining,
}) {
  final expiresAt = DateTime.utc(2026, 9, 7, 12, 15);
  return _pumpSetup(
    tester,
    locale: locale,
    size: size,
    scale: scale,
    relay: relay,
    now: () => expiresAt.subtract(remaining()),
    enrollment: HermesEnrollmentState.active(
      code: 'test-enrollment-code',
      expiresAt: expiresAt,
    ),
  );
}

/// Pumps the Simple setup panel in the [enrollment] state.
Future<void> _pumpSetup(
  WidgetTester tester, {
  required String locale,
  required Size size,
  required double scale,
  required Uri? relay,
  required DateTime Function() now,
  required HermesEnrollmentState enrollment,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await pumpDesignGolden(
    tester,
    locale: Locale(locale),
    brightness: Brightness.light,
    formFactor: DesignGoldenFormFactor.mobile,
    textScale: scale,
    overrides: [
      hermesManagementNowProvider.overrideWithValue(now),
      hermesManagementRelayBaseUriProvider.overrideWithValue(relay),
    ],
    home: SettingsScaffold(
      title: 'Agents',
      ambient: false,
      child: ListView(children: [_panel(enrollment)]),
    ),
  );
}

HermesEnrollmentPanel _panel(HermesEnrollmentState enrollment) =>
    HermesEnrollmentPanel(
      state: HermesManagementState(
        access: HermesManagementAccess.ready,
        freshness: HermesTopologyFreshness.none,
        gateways: const [],
        activeOperation: null,
        activeTarget: null,
        enrollment: enrollment,
        lastResult: null,
        lastSuccessfulRemoteObservationTime: null,
      ),
      managementEnabled: true,
      onIssueEnrollmentCode: () {},
    );

void _expectWholeWords(WidgetTester tester, Finder text) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find.descendant(of: text, matching: find.byType(RichText)),
  );
  expect(
    paragraph.size.width,
    greaterThanOrEqualTo(
      paragraph.getMinIntrinsicWidth(double.infinity).floor(),
    ),
    reason: 'no word is split',
  );
}

class _Remote implements HermesManagementRemoteRepository {
  @override
  HermesManagementRemoteOperation beginOperation() => _Operation();
}

class _Operation implements HermesManagementRemoteOperation {
  @override
  Future<HermesRemoteManagementTopology> refresh() async =>
      HermesRemoteManagementTopology(const []);
  @override
  Future<bool> synchronizeRuntime() async => true;
  @override
  void close() {}
  // This fixture only exercises the read-only management projection.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
