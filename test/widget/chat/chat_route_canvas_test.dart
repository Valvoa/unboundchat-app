// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/features/chat/data/providers/chat_service_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/real_icon_model.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import 'helpers/hermes_rich_message_fixture.dart' show HermesRichTestLifecycle;

const _phoneSize = Size(412, 892);

// Inspect the actual paint ancestors, rather than assuming that an opaque
// widget color remains opaque after a route applies its fade and transform.
void _expectRouteCover(WidgetTester tester, {required String frame}) {
  final screen = tester.element(find.byType(ChatScreen));
  final canvas = screen.chroma.canvas;
  var covered = false;
  screen.visitAncestorElements((element) {
    if (element.widget is Navigator) return false;
    if (element.widget case ColoredBox(color: final color)) {
      if (color != canvas || color.a != 1) return true;
      final box = element.renderObject! as RenderBox;
      if (box.size != _phoneSize) return true;
      var alpha = 1.0;
      final fillsScreen =
          box.localToGlobal(Offset.zero) == Offset.zero &&
          box.localToGlobal(box.size.bottomRight(Offset.zero)) ==
              _phoneSize.bottomRight(Offset.zero);
      element.visitAncestorElements((parent) {
        if (parent.widget is Navigator) return false;
        final render = parent is RenderObjectElement
            ? parent.renderObject
            : null;
        if (render is RenderOpacity) alpha *= render.opacity;
        if (render is RenderAnimatedOpacity) alpha *= render.opacity.value;
        return true;
      });
      covered |= alpha == 1 && fillsScreen;
    }
    return true;
  });
  expect(
    covered,
    isTrue,
    reason: '$frame: the chat must cover the list with an unfaded, full canvas',
  );
}

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
    AppLayoutClass.debugOverride = AppLayoutClass.phone;
    AppMotionFx.debugAmbientLoopsEnabled = false;
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppLayoutClass.debugOverride = null;
    AppMotionFx.debugAmbientLoopsEnabled = true;
  });

  for (final hermes in [false, true]) {
    for (final desktop in [false, true]) {
      for (final dark in [false, true]) {
        for (final reduced in [false, true]) {
          testWidgets(
            '${hermes ? 'Hermes' : 'local'} list push/pop has no ghost '
            '${dark ? 'dark' : 'light'} reduced=$reduced desktop=$desktop',
            (tester) async {
              if (hermes) await warmRealIconModel();
              PlatformUI.debugIsDesktopOverride = desktop;
              final duration = desktop ? AppMotion.fast : AppMotion.slow;
              tester.view.physicalSize = _phoneSize;
              tester.view.devicePixelRatio = 1;
              addTearDown(tester.view.resetPhysicalSize);
              addTearDown(tester.view.resetDevicePixelRatio);
              final (:overrides, :db) = createTestOverrides();
              addTearDown(db.close);
              final repository = DriftHermesMessengerRepository(db);
              final conversation = hermes
                  ? await (() async {
                      final binding = await repository.bindChannel(
                        gatewayId: 'test-gateway',
                        localDeviceId: 'test-device',
                        channelId: 'test-channel',
                        displayName: 'Route test chat',
                      );
                      await repository.queueText(
                        conversationId: binding.conversationId,
                        text: 'Hermes saved message',
                      );
                      return (db.select(db.conversations)..where(
                            (row) => row.id.equals(binding.conversationId),
                          ))
                          .getSingle();
                    })()
                  : await insertTestConversation(db, title: 'Route test chat');
              final messages = hermes
                  ? await repository
                        .watchConversationMessages(conversation.id)
                        .first
                  : [
                      await insertTestMessage(
                        db,
                        conversationId: conversation.id,
                        content: 'Local saved message',
                      ),
                    ];

              final configuration = ProviderContainer();
              final actualRouter = configuration.read(appRouterProvider);
              // Keep the shipped workspace Navigator and page builders. Only the
              // startup/auth gate is omitted; its services are outside this probe.
              final startup =
                  actualRouter.configuration.routes.single as ShellRoute;
              final router = GoRouter(routes: startup.routes);
              addTearDown(() {
                router.dispose();
                configuration.dispose();
              });
              await tester.pumpWidget(
                ProviderScope(
                  overrides: [
                    ...overrides,
                    ...streamOverrides(conversations: [conversation]),
                    messagesProvider(
                      conversation.id,
                    ).overrideWith((_) => Stream.value(messages)),
                    liveConversationProvider(
                      conversation.id,
                    ).overrideWithValue(AsyncData(conversation)),
                    hermesMessengerRepositoryProvider.overrideWithValue(
                      repository,
                    ),
                    hermesRichMessengerRepositoryProvider.overrideWithValue(
                      repository,
                    ),
                    appLifecycleServiceProvider.overrideWithValue(
                      HermesRichTestLifecycle(),
                    ),
                  ],
                  child: MaterialApp.router(
                    theme: dark ? AppTheme.dark : AppTheme.light,
                    localizationsDelegates:
                        AppLocalizations.localizationsDelegates,
                    supportedLocales: AppLocalizations.supportedLocales,
                    routerConfig: router,
                    builder: (context, child) => MediaQuery(
                      data: MediaQuery.of(
                        context,
                      ).copyWith(disableAnimations: reduced),
                      child: child!,
                    ),
                  ),
                ),
              );
              await tester.pumpAndSettle();
              expect(find.byType(ConversationsListScreen), findsOneWidget);
              await tester.tap(find.text('Route test chat'));
              await tester.pump();
              // GoRouter publishes the pushed page after its routing microtask.
              // Start sampling on its first mounted frame, without advancing time.
              await tester.pump();
              _expectRouteCover(tester, frame: 'push first frame');
              for (final fraction in [25, 50, 75]) {
                await tester.pump(duration ~/ 4);
                _expectRouteCover(tester, frame: 'push $fraction%');
              }
              await tester.pumpAndSettle();
              expect(
                find.text(
                  hermes ? 'Hermes saved message' : 'Local saved message',
                ),
                findsOneWidget,
              );
              if (hermes) {
                expect(find.byType(HermesMessageHistory), findsOneWidget);
              }
              if (reduced) {
                expect(
                  find.ancestor(
                    of: find.byType(ChatScreen),
                    matching: find.byType(Opacity),
                  ),
                  findsNothing,
                );
              }
              router.pop();
              await tester.pump();
              _expectRouteCover(tester, frame: 'pop first frame');
              for (final fraction in [25, 50, 75]) {
                await tester.pump(duration ~/ 4);
                _expectRouteCover(tester, frame: 'pop $fraction%');
              }
              await tester.pumpAndSettle();
              expect(find.byType(ChatScreen), findsNothing);
              expect(find.byType(ConversationsListScreen), findsOneWidget);
              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pumpAndSettle();
              await tester.runAsync(db.close);
            },
          );
        }
      }
    }
  }
}
