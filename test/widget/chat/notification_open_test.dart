// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/navigation/chat_notification_navigation.dart';
import 'package:unboundchat/core/navigation/notification_chat_target.dart';
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_missed_messages_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/agent/agent_run_notification_service.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/hermes/hermes_push_coordinator.dart';
import 'package:unboundchat/services/hermes/hermes_push_signal.dart';

import '../../helpers/test_data_builders.dart';

const _viewport = Key('transcript-viewport');

/// Exercises the production scroll owner for each conversation engine.
/// Ordinary chat rows have fixed heights to make viewport assertions stable.
class _Transcript extends StatefulWidget {
  const _Transcript({required this.target, required this.hermes});
  final SearchNavigationTarget target;
  final bool hermes;
  @override
  State<_Transcript> createState() => _TranscriptState();
}

class _TranscriptState extends State<_Transcript> {
  final history = HermesMessageHistoryController();
  late final scroll = ChatScrollController(
    scrollTargetMessageId: widget.target.messageId,
    onScrolledToTarget: () {},
    reduceMotion: () => true,
  );
  final List<Message> messages = List.generate(
    70,
    (i) =>
        buildTestMessage(id: i + 1, conversationId: 42, content: 'Answer $i'),
  );
  @override
  void dispose() {
    history.dispose();
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.hermes) {
      scroll.setViewportExtent(600);
      scroll.updateMessages(messages, isStreaming: false);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) scroll.scrollToTargetMessage(messages, isStreaming: false);
      });
    }
    return Scaffold(
      body: Center(
        child: SizedBox(
          key: _viewport,
          height: 600,
          width: 400,
          child: widget.hermes
              ? HermesMessageHistory(
                  messages: messages,
                  controller: history,
                  searchNavigationTarget: widget.target,
                )
              : NotificationListener<ScrollMetricsNotification>(
                  onNotification: scroll.onScrollMetricsNotification,
                  child: NotificationListener<ScrollNotification>(
                    onNotification: scroll.onScrollNotification,
                    child: ScrollablePositionedList.builder(
                      reverse: true,
                      itemCount: messages.length,
                      itemScrollController: scroll.itemScrollController,
                      itemPositionsListener: scroll.itemPositionsListener,
                      scrollOffsetController: scroll.scrollOffsetController,
                      itemBuilder: (_, index) {
                        final message = messages[messages.length - index - 1];
                        return SizedBox(
                          key: ValueKey(message.id),
                          height: 120,
                          child: Text(message.content),
                        );
                      },
                    ),
                  ),
                ),
        ),
      ),
    );
  }
}

Future<void> _frames(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    tester.binding.scheduleFrame();
    await tester.pump(const Duration(milliseconds: 25));
  }
}

void main() {
  late AgentRunNotificationService notifications;
  late NotificationRouteAdmission admission;
  setUp(() async {
    BackgroundStreamingService.clearPendingNotificationTap();
    notifications = AgentRunNotificationService(
      runs: const Stream.empty(),
      decodeMetadata: (_) => {},
      notify: (_, _, _) async {},
      isSupportedPlatform: () => true,
      routeNotification: (action) => admission.run(action),
    );
    await notifications.initializeTapRouting();
  });
  tearDown(() async => notifications.dispose());

  for (final mode in ['cold', 'warm', 'foreground']) {
    for (final source in ['chat', 'hermes', 'e2e']) {
      testWidgets('$mode $source commits only target and anchors its message', (
        tester,
      ) async {
        final container = ProviderContainer(
          overrides: [
            hermesMissedMessagesProvider.overrideWith(
              (ref, id) => Stream.value(const []),
            ),
            notificationChatTargetProvider.overrideWithValue(
              (target) async => SearchNavigationTarget(
                conversationId: target.conversationId,
                messageId: target.messageId ?? 70,
              ),
            ),
          ],
        );
        admission = container.read(notificationRouteAdmissionProvider);
        late BuildContext shellContext;
        final routes = <String>[];
        final router = GoRouter(
          initialLocation: mode == 'cold' ? '/' : '/chat/1',
          routes: [
            ShellRoute(
              builder: (context, _, child) {
                shellContext = context;
                return child;
              },
              routes: [
                GoRoute(path: '/', builder: (_, _) => const Scaffold()),
                GoRoute(
                  path: '/chat/:id',
                  builder: (_, state) => state.pathParameters['id'] == '42'
                      ? _Transcript(
                          target: state.extra as SearchNavigationTarget,
                          hermes: source != 'chat',
                        )
                      : const Text('Previous chat'),
                ),
              ],
            ),
          ],
        );
        router.routerDelegate.addListener(() {
          if (router.state.uri.path.startsWith('/chat/')) {
            routes.add(router.state.uri.toString());
          }
        });
        addTearDown(router.dispose);
        final signals = StreamController<HermesPushSignal>.broadcast(
          sync: true,
        );
        addTearDown(signals.close);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp.router(
              routerConfig: router,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
            ),
          ),
        );
        await _frames(tester);
        routes.clear();
        if (mode == 'warm') {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.hidden,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
        }
        if (source == 'chat') {
          final taps = listenForChatNotificationTaps(
            shellContext,
            notifications,
          );
          addTearDown(taps.cancel);
          await tester.runAsync(() async {
            BackgroundStreamingService.handleNotificationPayload('chat:42:7');
            await Future<void>.delayed(Duration.zero);
          });
        } else {
          final e2e = source == 'e2e';
          final ready = Completer<void>();
          final signal = HermesPushSignal.tap(
            eventType: 'unbound_relay_event',
            gatewayId: 'gw-1',
            channelId: e2e ? 'e2e' : 'channel-1',
            eventId: e2e ? 'e2e:device:1:42' : 'event-1',
            cursor: 42,
          );
          final coordinator = HermesPushCoordinator(
            signalStream: signals.stream,
            loadPendingSignals: () async => mode == 'cold' ? [signal] : [],
            acknowledgeSignal: (_) async {},
            activeSession: () async {
              await ready.future;
              return HermesPushActiveSession(
                identity: 'account',
                generation: 1,
                synchronizeNow: () async {},
                synchronizeThrough:
                    ({required gatewayId, required cursor}) async => true,
              );
            },
            identityIsCurrent: (_, _) => true,
            findConversationId:
                ({required gatewayId, required channelId}) async => 42,
            findNotificationMessage:
                ({
                  required gatewayId,
                  required channelId,
                  required eventId,
                }) async => const HermesNotificationMessage(
                  title: 'private-title',
                  text: 'private-answer',
                  inboundAssistant: true,
                  conversationId: 42,
                  localMessageId: 7,
                ),
            resolveLocalE2eNavigation: (_) async {
              await ready.future;
              return (
                conversationId: 42,
                desktopAttention: false,
                failureCode: null,
                isCurrent: () => true,
              );
            },
            routeNotification: admission.run,
            acceptNotification: admission.accept,
            openConversation: (id) => openNotificationChat(
              shellContext,
              SearchNavigationTarget(conversationId: id),
            ),
            openMessage: (id, message) => openNotificationChat(
              shellContext,
              SearchNavigationTarget(conversationId: id, messageId: message),
            ),
          );
          addTearDown(coordinator.dispose);
          final startup = coordinator.start();
          if (mode != 'cold') {
            await startup;
            signals.add(signal);
          }
          await _frames(tester);
          expect(routes, isEmpty);
          expect(admission.pending, isTrue);
          ready.complete();
          await startup;
        }
        if (mode == 'warm') {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
        }
        await _frames(tester);
        final message = source == 'e2e' ? 70 : 7;
        expect(routes, ['/chat/42?message=$message']);
        expect(
          tester.widget<_Transcript>(find.byType(_Transcript)).target.messageId,
          message,
        );
        final bubble = find.byKey(
          source == 'chat'
              ? ValueKey<int>(message)
              : ValueKey<String>('hermes-message-$message'),
        );
        expect(bubble, findsOneWidget);
        expect(
          tester
              .getRect(bubble)
              .overlaps(tester.getRect(find.byKey(_viewport))),
          isTrue,
        );
        expect(admission.pending, isFalse);
        if (source == 'hermes') {
          final history = tester.widget<HermesMessageHistory>(
            find.byType(HermesMessageHistory),
          );
          history.controller.scrollToMessage(
            messageIndex: 69,
            messageCount: 70,
            duration: Duration.zero,
          );
          await _frames(tester);
          final previousTarget = find.byKey(
            const ValueKey<String>('hermes-message-7'),
          );
          expect(
            previousTarget.evaluate().isEmpty ||
                !tester
                    .getRect(previousTarget)
                    .overlaps(tester.getRect(find.byKey(_viewport))),
            isTrue,
          );
          await admission.run(
            () => openNotificationChat(
              shellContext,
              const SearchNavigationTarget(conversationId: 42, messageId: 7),
            ),
          );
          await _frames(tester);
          expect(previousTarget, findsOneWidget);
          expect(
            tester
                .getRect(previousTarget)
                .overlaps(tester.getRect(find.byKey(_viewport))),
            isTrue,
          );
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        container.dispose();
      });
    }
  }
}
