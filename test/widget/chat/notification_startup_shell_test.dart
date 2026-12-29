// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/process_exit_reasons.dart';
import 'package:drift/native.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/core/navigation/chat_route_record.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_push_signal.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/hermes/desktop/hermes_desktop_notification_provider.dart';

import '../../helpers/real_icon_model.dart';
import '../../unit/services/hermes/hermes_fcm_platform_fixture.dart'
    show createHermesFcmPlatformFixture;
import '../../unit/services/analytics/low_memory_exit_fixture.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

final _identity = LocalDataIdentity.authenticated('notification-test-owner');

enum _Scenario {
  local,
  locked,
  partition,
  missingBinding,
  restored,
  tapListener,
  loadFailure,
}

const _wake = HermesPushSignal.wake(
  eventType: 'unbound_relay_event',
  gatewayId: 'gateway',
  channelId: 'channel',
  eventId: 'earlier-wake',
  cursor: 1,
);
const _tap = HermesPushSignal.tap(
  eventType: 'unbound_relay_event',
  gatewayId: 'gateway',
  channelId: 'channel',
  eventId: 'tapped-event',
  cursor: 2,
);

class _NotificationPlugin extends Fake
    implements FlutterLocalNotificationsPlugin {
  final ready = Completer<bool?>();
  bool entered = false;
  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) {
    entered = true;
    return ready.future;
  }

  @override
  Future<NotificationAppLaunchDetails?>
  getNotificationAppLaunchDetails() async =>
      const NotificationAppLaunchDetails(false);
}

Future<void> _frames(WidgetTester tester, [void Function()? onFrame]) async {
  for (var i = 0; i < 30; i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 10));
    onFrame?.call();
  }
}

void main() {
  setUp(() async {
    await initTestPreferences();
    await warmRealIconModel();
    AppMotionFx.debugAmbientLoopsEnabled = false;
    PlatformUI.debugIsDesktopOverride = false;
    AppLayoutClass.debugOverride = AppLayoutClass.phone;
  });
  tearDown(() {
    AppMotionFx.debugAmbientLoopsEnabled = true;
    PlatformUI.debugIsDesktopOverride = null;
    AppLayoutClass.debugOverride = null;
  });

  const names = {
    _Scenario.local:
        'cold local tap paints real Hermes chat while relay is held',
    _Scenario.locked: 'locked cold tap retains cover while relay is held',
    _Scenario.partition:
        'unready partition cold tap retains cover while relay is held',
    _Scenario.missingBinding:
        'missing binding cold tap retains cover while relay is held',
    _Scenario.restored:
        'cold tap paints tapped chat before restored candidate or home',
    _Scenario.tapListener:
        'startup cover waits for tap listener after Hermes discovery',
    _Scenario.loadFailure:
        'pending signal load failure drops startup cover and logs once',
  };
  for (final scenario in _Scenario.values) {
    testWidgets(names[scenario]!, (tester) async {
      final setup = createTestOverrides();
      await setup.db.close();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: _identity,
      );
      final repository = DriftHermesMessengerRepository(db);
      final binding = await repository.bindChannel(
        gatewayId: 'gateway',
        localDeviceId: 'device',
        channelId: scenario == _Scenario.missingBinding
            ? 'other-channel'
            : 'channel',
        displayName: 'Tapped chat',
      );
      await repository.queueText(
        conversationId: binding.conversationId,
        text: 'Local transcript',
      );
      final other = await repository.bindChannel(
        gatewayId: 'gateway',
        localDeviceId: 'device',
        channelId: 'restored',
        displayName: 'Restored chat',
      );
      final loaded = Completer<void>();
      final pending = Completer<void>();
      final platform = createHermesFcmPlatformFixture(
        pendingSignals: () async {
          loaded.complete();
          await pending.future;
          if (scenario == _Scenario.loadFailure) {
            throw StateError('pending_load');
          }
          return [
            _wake.toPlatformMap(),
            if (scenario != _Scenario.local &&
                scenario != _Scenario.loadFailure)
              _tap.toPlatformMap(),
          ];
        },
      );
      final bridge = HermesAndroidFcmBridge(platform: platform.platform);
      var restoredClaimed = false;
      final messenger = tester.binding.defaultBinaryMessenger;
      const exits = MethodChannel(
        MethodChannelProcessExitReasonSource.channelName,
      );
      final savedAt = DateTime.now().millisecondsSinceEpoch - 2000;
      messenger.setMockMethodCallHandler(exits, (call) async {
        if (call.method == 'recentExitReasons') {
          restoredClaimed = true;
          return lowMemoryExitReply(killedAtMs: savedAt + 1000);
        }
        return null;
      });
      final restored = BackgroundChatStore(
        const MethodChannelProcessExitReasonSource(),
      );
      if (scenario == _Scenario.restored) {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setStringList(BackgroundChatStore.preferenceKey, [
          other.conversationId.toString(),
          _identity.namespace!,
          savedAt.toString(),
        ]);
      }
      final relay = Completer<HermesRelaySession?>();
      var relayRequested = false;
      final plugin = _NotificationPlugin();
      if (scenario != _Scenario.tapListener) plugin.ready.complete(true);
      final notifications = AgentRunNotificationService(
        runs: const Stream.empty(),
        decodeMetadata: (_) => {},
        notifications: plugin,
        isSupportedPlatform: () => true,
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [
          ...setup.overrides.where(
            (override) => override.origin != databaseProvider,
          ),
          databaseProvider.overrideWithValue(db),
          agentRunNotificationServiceProvider.overrideWithValue(notifications),
          hermesDesktopNotificationServiceProvider.overrideWithValue(null),
          hermesMediaVaultProvider.overrideWithValue(null),
          localDataIdentityProvider.overrideWithBuild((_, _) => _identity),
          localDataPartitionControllerProvider.overrideWithBuild(
            (_, _) => scenario == _Scenario.partition
                ? LocalDataPartitionState.switching(
                    activeIdentity: _identity,
                    targetIdentity: _identity,
                  )
                : LocalDataPartitionState.ready(_identity),
          ),
          backgroundChatStoreProvider.overrideWithValue(
            scenario == _Scenario.restored
                ? restored
                : BackgroundChatStore(null),
          ),
          cachedAgentProfilesProvider.overrideWithValue(const {}),
          isAppLockResolvedProvider.overrideWithValue(true),
          isAppLockedProvider.overrideWithValue(scenario == _Scenario.locked),
          hermesMessengerRepositoryProvider.overrideWithValue(repository),
          hermesRichMessengerRepositoryProvider.overrideWithValue(repository),
          hermesAndroidFcmBridgeProvider.overrideWithValue(bridge),
          hermesRelaySessionProvider.overrideWith((_) {
            relayRequested = true;
            return relay.future;
          }),
        ],
      );
      final router = container.read(appRouterProvider);
      Future<void> cleanup() async {
        if (!plugin.ready.isCompleted) plugin.ready.complete(true);
        if (!pending.isCompleted) pending.complete();
        if (!relay.isCompleted) relay.complete(null);
        await _frames(tester);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        container.dispose();
        final cleanup = Future.wait([
          bridge.dispose(),
          notifications.dispose(),
        ]);
        await _frames(tester);
        await cleanup;
        await db.close();
        messenger.setMockMethodCallHandler(exits, null);
      }

      try {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp.router(
              routerConfig: router,
              theme: AppTheme.light,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
            ),
          ),
        );
        final privateFrames = <String>[];
        void recordFrame() {
          final chats = tester.widgetList<ChatScreen>(find.byType(ChatScreen));
          for (final chat in chats) {
            final element = tester.element(find.byWidget(chat));
            if (TickerMode.valuesOf(element).enabled) {
              privateFrames.add('chat:${chat.conversationId}');
            }
          }
          if (find
              .byType(ConversationsListScreen)
              .evaluate()
              .any(
                (element) =>
                    TickerMode.valuesOf(element).enabled &&
                    ModalRoute.of(element)?.isCurrent == true,
              )) {
            privateFrames.add('home');
          }
        }

        await _frames(tester, recordFrame);
        expect(loaded.isCompleted, isTrue);
        expect(
          container.read(notificationRouteAdmissionProvider).pending,
          isTrue,
          reason: 'Discovery is still unresolved',
        );
        expect(privateFrames, isEmpty);
        pending.complete();
        await _frames(tester, recordFrame);
        if (scenario == _Scenario.loadFailure) {
          expect(
            container.read(notificationRouteAdmissionProvider).pending,
            isFalse,
          );
          expect(
            logs.where(
              (line) => line.contains(
                'event=agent.run_notification_initialization.failed',
              ),
            ),
            hasLength(1),
          );
          expect(tester.takeException(), isNull);
          return;
        }
        if (scenario != _Scenario.partition) expect(relayRequested, isTrue);
        if (scenario == _Scenario.local) {
          platform.emit(_tap.toPlatformMap());
        }
        await _frames(tester, recordFrame);
        if (scenario == _Scenario.tapListener) {
          expect(plugin.entered, isTrue);
          expect(router.state.uri.path, '/chat/${binding.conversationId}');
          expect(
            container.read(notificationRouteAdmissionProvider).pending,
            isTrue,
          );
          expect(
            privateFrames,
            isEmpty,
            reason: 'Tap initialization still owns startup probe',
          );
          plugin.ready.complete(true);
          await _frames(tester, recordFrame);
        }
        expect(relay.isCompleted, isFalse);
        if (scenario == _Scenario.locked ||
            scenario == _Scenario.partition ||
            scenario == _Scenario.missingBinding) {
          expect(
            container.read(notificationRouteAdmissionProvider).pending,
            isTrue,
          );
          expect(privateFrames, isEmpty);
          expect(find.byType(HermesMessageHistory), findsNothing);
          expect(
            logs.any((line) => line.contains('action=transcript_subscribe')),
            isFalse,
          );
          expect(tester.takeException(), isNull);
          return;
        }
        expect(router.state.uri.path, '/chat/${binding.conversationId}');
        expect(
          container.read(notificationRouteAdmissionProvider).pending,
          isFalse,
          reason:
              'Local route committed; relay catch-up must not retain startup cover',
        );
        final chat = tester.element(find.byType(ChatScreen));
        expect(TickerMode.valuesOf(chat).enabled, isTrue);
        expect(
          find.ancestor(
            of: find.byType(ChatScreen),
            matching: find.byWidgetPredicate(
              (widget) => widget is Offstage && widget.offstage,
            ),
          ),
          findsNothing,
        );
        expect(find.byType(HermesMessageHistory), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(HermesMessageHistory),
            matching: find.text('Local transcript'),
          ),
          findsOneWidget,
        );
        expect(
          logs.any(
            (line) => line.contains(
              'event=ui.hermes_chat_action.started action=transcript_subscribe',
            ),
          ),
          isTrue,
        );
        if (scenario == _Scenario.restored) {
          expect(restoredClaimed, isTrue);
          expect(privateFrames, isNotEmpty);
          expect(
            privateFrames.toSet(),
            {'chat:${binding.conversationId}'},
            reason: 'Every painted private frame belongs to the tapped chat',
          );
        }
        expect(tester.takeException(), isNull);
      } finally {
        await cleanup();
      }
    });
  }
}
