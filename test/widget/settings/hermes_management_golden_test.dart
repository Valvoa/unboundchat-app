// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart'
    show AsyncData, ProviderScope;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_model_access_summary.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_runtime_sync_status.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart'
    show HermesRelayTransportException, HermesRelayTransportFailure;
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/history_import_fake.dart';
import 'package:unboundchat/features/hermes/hermes_history_import_controller.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_history_import_screen.dart';
import 'package:unboundchat/features/e2e/data/history_import_provider.dart';
import '../../helpers/test_app.dart';

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    testWidgets('OpenClaw approval ${brightness.name} phone golden', (
      tester,
    ) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      await initTestPreferences();
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        overrides: [
          ..._overrides(
            _GoldenRemote(),
            profilesDefault: false,
            routeOverridden: true,
          ),
          cachedAgentProfilesProvider.overrideWithValue(const {
            'claw': AgentProfile(
              engine: AgentEngineKind.openclaw,
              displayName: 'studio',
              state: AgentProfileState.approvalRequired,
              approvalRequestId: 'request_123',
              capabilities: AgentCapabilities.openclaw,
            ),
          }),
          hermesE2eGatewaysProvider.overrideWith(
            (ref) async => {
              'claw': <String, dynamic>{'routing': 'hosted'},
            },
          ),
          e2eUsableGatewayIdsProvider.overrideWithValue(const {'claw'}),
        ],
        home: const HermesManagementScreen(),
        tickerModeEnabled: true,
      );
      await tester.pumpAndSettle();
      final card = find.byKey(const ValueKey('hermes-e2e-gateway-claw'));
      await tester.scrollUntilVisible(
        card,
        300,
        scrollable: find
            .descendant(
              of: find.byKey(const ValueKey('hermes-management-scroll')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      await expectLater(
        find.byType(HermesManagementScreen),
        matchesGoldenFile(
          'goldens/openclaw_approval_${brightness.name}_mobile.png',
        ),
      );
    });
  }

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets(
        '${brightness.name} ${formFactor.name} Hermes gateway card golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          final remote = _GoldenRemote();
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: _overrides(remote),
            home: const HermesManagementScreen(),
            tickerModeEnabled: true,
          );
          await tester.pumpAndSettle();
          final card = find.byType(OpenCornerBox).first;
          await tester.ensureVisible(card);
          await tester.pump();
          await expectLater(
            card,
            matchesGoldenFile(
              'goldens/hermes_gateway_card_${brightness.name}_${formFactor.name}.png',
            ),
          );
        },
      );

      testWidgets(
        '${brightness.name} ${formFactor.name} unknown Simple agent card golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          // The relay never answered: the saved row has no status yet.
          final remote = _GoldenRemote()
            ..refreshFailure = const HermesRelayTransportException(
              HermesRelayTransportFailure.networkUnavailable,
            );
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: _overrides(remote, cache: _savedAlphaCache),
            home: const HermesManagementScreen(),
            tickerModeEnabled: true,
          );
          await tester.pumpAndSettle();
          final card = find.byKey(
            const ValueKey('hermes-gateway-desktop-alpha'),
          );
          await tester.ensureVisible(card);
          await tester.pump();
          expect(find.textContaining('Unknown'), findsOneWidget);
          await expectLater(
            card,
            matchesGoldenFile(
              'goldens/hermes_unknown_agent_card_${brightness.name}_${formFactor.name}.png',
            ),
          );
        },
      );

      for (final reason in [
        HermesRuntimeSyncStatus.noSession,
        HermesRuntimeSyncStatus.signingOut,
        HermesRuntimeSyncStatus.failed,
      ]) {
        testWidgets(
          '${brightness.name} ${formFactor.name} sync pending ${reason.name} '
          'banner golden',
          (tester) async {
            prepareDesignGoldenViewport(tester, formFactor);
            await initTestPreferences();
            final remote = _GoldenRemote()..synchronizeResult = false;
            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: formFactor,
              overrides: _overrides(remote),
              home: const HermesManagementScreen(),
              tickerModeEnabled: true,
            );
            await tester.pumpAndSettle();
            ProviderScope.containerOf(
              tester.element(find.byType(HermesManagementScreen)),
            ).read(hermesRuntimeSyncStatusProvider.notifier).record(reason);
            await tester.pumpAndSettle();
            final banner = find.byKey(const ValueKey('hermes-last-result'));
            await tester.ensureVisible(banner);
            await tester.pump();
            await expectLater(
              banner,
              matchesGoldenFile(
                'goldens/hermes_sync_pending_${reason.name}_${brightness.name}_${formFactor.name}.png',
              ),
            );
          },
        );
      }

      testWidgets(
        '${brightness.name} ${formFactor.name} Hermes management golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          final remote = _GoldenRemote();

          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: _overrides(remote),
            home: const HermesManagementScreen(),
            tickerModeEnabled: true,
          );
          // The screen already loaded remote status on open; the explicit tap
          // keeps this golden on the manually refreshed path.
          await tester.tap(find.byKey(const ValueKey('hermes-refresh-agents')));
          await tester.pumpAndSettle();
          expect(remote.refreshCalls, 2);
          final scrollable = find
              .descendant(
                of: find.byKey(const ValueKey('hermes-management-scroll')),
                matching: find.byWidgetPredicate(
                  (widget) =>
                      widget is Scrollable &&
                      widget.axisDirection == AxisDirection.down,
                ),
              )
              .first;
          final scrollState = tester.state<ScrollableState>(scrollable);
          final headingTop = tester.getTopLeft(find.text('AGENTS')).dy;
          final refreshTop = tester
              .getTopLeft(find.byKey(const ValueKey('hermes-refresh-agents')))
              .dy;
          final targetTop = headingTop < refreshTop ? headingTop : refreshTop;
          final viewportTop = tester.getTopLeft(scrollable).dy;
          scrollState.position.jumpTo(
            (scrollState.position.pixels + targetTop - viewportTop).clamp(
              scrollState.position.minScrollExtent,
              scrollState.position.maxScrollExtent,
            ),
          );
          await tester.pump();

          final root = find.byType(HermesManagementScreen);
          expect(root, findsOneWidget);
          expect(find.text('Hermes · …ha'), findsOneWidget);
          expect(find.text('Research planning'), findsNothing);
          await expectLater(
            root,
            matchesGoldenFile(
              'goldens/hermes_management_${brightness.name}_'
              '${formFactor.name}.png',
            ),
          );
        },
      );

      testWidgets(
        '${brightness.name} ${formFactor.name} Hermes encryption golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          final remote = _GoldenRemote();

          // One connector agent, one legacy gateway it replaced, and one
          // legacy gateway that can still move.
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              ..._overrides(remote, routeOverridden: true),
              hermesE2eGatewaysProvider.overrideWith(
                (ref) async => <String, dynamic>{
                  'connector-gamma': {'legacySource': 'desktop-beta'},
                },
              ),
              // The connector runtime itself is outside this visual test.
              e2eUsableGatewayIdsProvider.overrideWithValue(const {
                'connector-gamma',
              }),
              hermesModelAccessSummaryProvider(
                'connector-gamma',
              ).overrideWithValue(const HermesModelAccessReady('OpenRouter')),
            ],
            home: const HermesManagementScreen(),
            tickerModeEnabled: true,
          );
          await tester.pumpAndSettle();
          final pair = find.byKey(const ValueKey('hermes-e2e-pair'));
          expect(pair, findsOneWidget);
          expect(
            find.byKey(const ValueKey('hermes-e2e-gateway-connector-gamma')),
            findsOneWidget,
          );
          final scrollable = find
              .descendant(
                of: find.byKey(const ValueKey('hermes-management-scroll')),
                matching: find.byType(Scrollable),
              )
              .first;
          final position = tester.state<ScrollableState>(scrollable).position;
          // Match the master framing before checking controls below the fold.
          final pairBox = tester.renderObject(pair);
          final pairStart = RenderAbstractViewport.of(
            pairBox,
          ).getOffsetToReveal(pairBox, 0).offset;
          position.jumpTo(pairStart - AppSpacing.m);
          await tester.pump();
          expect(
            tester.getTopLeft(pair).dy,
            closeTo(tester.getTopLeft(scrollable).dy + AppSpacing.m, 0.01),
            reason: 'Preserve the master capture at the Encrypted setup row.',
          );
          await expectLater(
            find.byType(HermesManagementScreen),
            matchesGoldenFile(
              'goldens/hermes_encryption_${brightness.name}_'
              '${formFactor.name}.png',
            ),
          );

          final turnOn = find.byKey(
            const ValueKey('hermes-e2e-turn-on-desktop-alpha'),
          );
          final captureOffset = position.pixels;
          if (turnOn.evaluate().isEmpty) {
            // A lazy row needs a drag to build before it can be end-aligned.
            await tester.scrollUntilVisible(
              turnOn,
              1,
              scrollable: scrollable,
              continuous: true,
              maxScrolls: 800,
            );
            await tester.pump();
          }
          final turnOnBox = tester.renderObject(turnOn);
          final turnOnEnd = RenderAbstractViewport.of(
            turnOnBox,
          ).getOffsetToReveal(turnOnBox, 1).offset;
          position.jumpTo(
            turnOnEnd.clamp(captureOffset, position.maxScrollExtent),
          );
          await tester.pump();
          expect(
            tester.getBottomRight(turnOn).dy,
            lessThanOrEqualTo(tester.getBottomRight(scrollable).dy + 0.01),
          );
          expect(turnOn, findsOneWidget);
          expect(
            find.byKey(const ValueKey('hermes-e2e-turn-on-desktop-beta')),
            findsNothing,
          );
          final turnOnRows = tester
              .widgetList<SettingsRow>(find.byType(SettingsRow))
              .where((row) => row.title == 'Turn on end-to-end encryption');
          expect(turnOnRows, isNotEmpty);
          for (final row in turnOnRows) {
            expect(
              row.subtitle,
              "Then UnboundChat's servers can't read your chats.",
            );
          }
          for (final row
              in tester
                  .widgetList<SettingsRow>(find.byType(SettingsRow))
                  .where(
                    (row) => row.title != 'Turn on end-to-end encryption',
                  )) {
            expect(
              row.subtitle,
              isNot('Simple mode · our server can technically read messages'),
            );
          }
        },
      );

      testWidgets(
        '${brightness.name} ${formFactor.name} Hermes enrollment golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          final remote = _GoldenRemote();

          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: _overrides(remote),
            home: const HermesManagementScreen(),
            tickerModeEnabled: true,
          );

          await tester.tap(find.byKey(const ValueKey('hermes-simple-choice')));
          await tester.pump();
          final root = find.byType(HermesManagementScreen);
          expect(
            find.byKey(const ValueKey('hermes-issue-enrollment-code')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('hermes-enrollment-countdown')),
            findsNothing,
          );
          await expectLater(
            root,
            matchesGoldenFile(
              'goldens/hermes_enrollment_${brightness.name}_'
              '${formFactor.name}.png',
            ),
          );
        },
      );

      testWidgets(
        '${brightness.name} ${formFactor.name} Hermes issued code golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          final remote = _GoldenRemote();

          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: _overrides(remote),
            home: const HermesManagementScreen(),
            tickerModeEnabled: true,
          );
          await tester.tap(find.byKey(const ValueKey('hermes-simple-choice')));
          await tester.pump();
          await tester.tap(
            find.byKey(const ValueKey('hermes-issue-enrollment-code')),
          );
          for (var frame = 0; frame < 4; frame++) {
            await tester.pump(const Duration(milliseconds: 1));
          }
          // Agents already exist here, so the duplicate warning intercepts.
          // Two of them means the destructive removal shortcut is ambiguous
          // and must not be offered.
          expect(find.text('Create a second agent?'), findsOneWidget);
          expect(
            find.byKey(const ValueKey('hermes-enroll-duplicate-revoke')),
            findsNothing,
          );
          await tester.tap(
            find.byKey(const ValueKey('hermes-enroll-duplicate-confirm')),
          );
          for (var frame = 0; frame < 4; frame++) {
            await tester.pump(const Duration(milliseconds: 1));
          }
          final code = find.text('synthetic-golden-code');
          await tester.ensureVisible(code);
          await tester.pump();
          final scrollable = find
              .descendant(
                of: find.byKey(const ValueKey('hermes-management-scroll')),
                matching: find.byType(Scrollable),
              )
              .first;
          final scrollState = tester.state<ScrollableState>(scrollable);
          scrollState.position.jumpTo(
            (scrollState.position.pixels - 56).clamp(
              scrollState.position.minScrollExtent,
              scrollState.position.maxScrollExtent,
            ),
          );
          await tester.pump();

          final root = find.byType(HermesManagementScreen);
          expect(code, findsOneWidget);
          expect(find.text('Expires in 5:00'), findsWidgets);
          await expectLater(
            root,
            matchesGoldenFile(
              'goldens/hermes_issued_code_${brightness.name}_'
              '${formFactor.name}.png',
            ),
          );
        },
      );
    }
  }
  testWidgets(
    'history row restores locally, shows progress and opens the import screen',
    (tester) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      await initTestPreferences();
      final history = FakeHistory()..pageGate = Completer<void>();
      history.saved = [
        {
          'session': 'private-session-a',
          'job': 'a' * 32,
          'conversationId': 1,
          'run': 'run',
          'runTotal': 2,
          'state': 'complete',
        },
        {
          'session': 'private-session-b',
          'job': 'b' * 32,
          'conversationId': 2,
          'run': 'run',
          'runTotal': 2,
          'state': 'cancelled',
        },
      ];
      history.jobs.addAll(history.saved);
      await pumpDesignGolden(
        tester,
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.mobile,
        overrides: [
          ..._overrides(
            _GoldenRemote(),
            history: history,
            routeOverridden: true,
          ),
          hermesE2eGatewaysProvider.overrideWith(
            (ref) async => {'connector-gamma': <String, dynamic>{}},
          ),
          e2eUsableGatewayIdsProvider.overrideWithValue(const {
            'connector-gamma',
          }),
        ],
        home: const HermesManagementScreen(),
        tickerModeEnabled: true,
      );
      await tester.pumpAndSettle();
      final row = find.byKey(
        const ValueKey('hermes-import-history-connector-gamma'),
      );
      await tester.scrollUntilVisible(
        row,
        400,
        scrollable: find
            .descendant(
              of: find.byKey(const ValueKey('hermes-management-scroll')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(tester.widget<SettingsRow>(row).subtitle, 'Paused · 1 of 2 done');
      expect(history.calls, ['local']);
      final container = ProviderScope.containerOf(
        tester.element(row),
        listen: false,
      );
      final work = container
          .read(
            hermesHistoryImportControllerProvider('connector-gamma').notifier,
          )
          .resume();
      await tester.pump();
      expect(tester.widget<SettingsRow>(row).subtitle, 'Importing 1 of 2');
      history.pageGate!.complete();
      await work;
      await tester.pump();
      expect(
        tester.widget<SettingsRow>(row).subtitle,
        'Bring in chats from before you connected',
      );
      await tester.ensureVisible(row);
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(find.byType(HermesHistoryImportScreen), findsOneWidget);
      expect(history.calls, contains('list:'));
    },
  );
}

List<Override> _overrides(
  _GoldenRemote remote, {
  HermesCachedManagementTopology? cache,
  FakeHistory? history,
  bool profilesDefault = true,
  bool routeOverridden = false,
}) => [
  chatEngineCatalogProvider.overrideWith(
    (_) => Stream.value(const ChatEngineCatalog(agents: [])),
  ),
  visibleConversationListViewProvider.overrideWithValue(const AsyncData([])),
  // These snapshots preserve management with relay discovery unavailable.
  addCodeAvailabilityProvider.overrideWith((ref, binding) async => false),
  // These connected snapshots include a successful connector observation.
  agentReachabilityProbeProvider.overrideWithValue((_) async {}),
  // Legacy snapshots used unavailable route discovery. Keep that state
  // explicit now that management authority needs its own storage mock.
  if (!routeOverridden)
    hermesE2eGatewaysProvider.overrideWith(
      (_) async => throw StateError('fixture_route_unavailable'),
    ),
  e2ePushRegistrationProvider.overrideWithValue(null),
  if (profilesDefault) cachedAgentProfilesProvider.overrideWithValue(const {}),
  hermesHistoryImportPortProvider.overrideWithValue(history ?? FakeHistory()),
  hermesManagementAccessProvider.overrideWithValue(
    HermesManagementAccess.ready,
  ),
  hermesManagementRemoteRepositoryProvider.overrideWithValue(remote),
  hermesManagementCacheRepositoryProvider.overrideWithValue(
    _GoldenCache(cache),
  ),
  hermesManagementRelayBaseUriProvider.overrideWithValue(
    Uri.parse('https://relay.example.test/api'),
  ),
  hermesManagementNowProvider.overrideWithValue(
    () => DateTime.utc(2026, 9, 7, 12),
  ),
  hermesManagementTimerFactoryProvider.overrideWithValue(
    (duration, callback) => _GoldenTimer(),
  ),
];

final class _GoldenCache implements HermesManagementCacheRepository {
  const _GoldenCache([this.topology]);

  final HermesCachedManagementTopology? topology;

  @override
  Stream<HermesCachedManagementTopology> watchManagementTopology() =>
      Stream.value(topology ?? HermesCachedManagementTopology(const []));
}

/// One saved Simple agent the relay has not described yet.
final _savedAlphaCache = HermesCachedManagementTopology([
  HermesCachedManagementGateway(
    gatewayId: 'desktop-alpha',
    availability: HermesManagementGatewayAvailability.available,
    recoveryBlocked: false,
    channels: const [],
  ),
]);

final class _GoldenRemote implements HermesManagementRemoteRepository {
  int refreshCalls = 0;
  Object? refreshFailure;
  bool synchronizeResult = true;

  @override
  HermesManagementRemoteOperation beginOperation() => _GoldenOperation(this);
}

final class _GoldenOperation implements HermesManagementRemoteOperation {
  const _GoldenOperation(this.remote);

  final _GoldenRemote remote;

  @override
  Future<HermesRemoteManagementTopology> refresh() async {
    remote.refreshCalls++;
    if (remote.refreshFailure case final failure?) throw failure;
    return HermesRemoteManagementTopology([
      HermesRemoteManagementGateway(
        gatewayId: 'desktop-alpha',
        connected: true,
        createdAt: DateTime.utc(2026, 8, 18, 9, 30),
        channels: [
          HermesRemoteManagementChannel(
            gatewayId: 'desktop-alpha',
            channelId: 'research',
            displayName: 'Research planning',
            archived: false,
            home: true,
            createdAt: DateTime.utc(2026, 8, 20, 10),
          ),
          HermesRemoteManagementChannel(
            gatewayId: 'desktop-alpha',
            channelId: 'release',
            displayName: 'Release notes and verification',
            archived: true,
            home: false,
            createdAt: DateTime.utc(2026, 8, 24, 15, 15),
          ),
        ],
      ),
      HermesRemoteManagementGateway(
        gatewayId: 'desktop-beta',
        connected: false,
        createdAt: DateTime.utc(2026, 9, 2, 8),
        channels: [
          HermesRemoteManagementChannel(
            gatewayId: 'desktop-beta',
            channelId: 'home-lab',
            displayName: 'Home lab operations',
            archived: false,
            home: true,
            createdAt: DateTime.utc(2026, 9, 2, 8, 5),
          ),
          HermesRemoteManagementChannel(
            gatewayId: 'desktop-beta',
            channelId: 'ideas',
            displayName: 'Long-running ideas and experiments',
            archived: false,
            home: false,
            createdAt: DateTime.utc(2026, 9, 3, 11, 45),
          ),
        ],
      ),
      for (var index = 3; index <= 5; index++)
        HermesRemoteManagementGateway(
          gatewayId: 'desktop-node-$index',
          connected: index.isOdd,
          createdAt: DateTime.utc(2026, 9, index, 9),
          channels: [
            HermesRemoteManagementChannel(
              gatewayId: 'desktop-node-$index',
              channelId: 'operations-$index',
              displayName: 'Operations $index',
              archived: false,
              home: false,
              createdAt: DateTime.utc(2026, 9, index, 9, 10),
            ),
          ],
        ),
    ]);
  }

  @override
  Future<HermesRemoteEnrollmentCode> issueEnrollmentCode() async =>
      HermesRemoteEnrollmentCode(
        code: 'synthetic-golden-code',
        expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
      );

  @override
  Future<HermesRemoteManagementChannel> createChannel({
    required String gatewayId,
    required String displayName,
  }) => throw UnsupportedError('Not used by golden tests');

  @override
  Future<HermesRemoteManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) => throw UnsupportedError('Not used by golden tests');

  @override
  Future<HermesRemoteManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  }) => throw UnsupportedError('Not used by golden tests');

  @override
  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  }) => throw UnsupportedError('Not used by golden tests');

  @override
  Future<void> revokeGateway(String gatewayId) =>
      throw UnsupportedError('Not used by golden tests');

  @override
  Future<bool> synchronizeRuntime() async => remote.synchronizeResult;

  @override
  void close() {}
}

final class _GoldenTimer implements Timer {
  var _active = true;

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}
