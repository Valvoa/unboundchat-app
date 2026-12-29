// SPDX-License-Identifier: MIT
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/new_agent_chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_send_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/composer/media_draft_tray.dart';

import '../../../helpers/test_app.dart' show initTestPreferences;

void main() {
  setUp(initTestPreferences);
  for (final failureAt in [0, 1, 2]) {
    final failSecond = failureAt == 2;
    testWidgets(
      'new chat uses the existing attachment flow; failure at=$failureAt',
      (tester) async {
        const engine = HermesEngine(gatewayId: 'home');
        final picker = _Picker();
        final calls = <(int?, String, HermesStoredMedia?)>[];
        var shouldFail = failureAt != 0;
        final firstSend = Completer<void>();
        final logs = <String>[];
        final exported = <String>[];
        AppLogger.instance.installSessionSink(exported.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        AppLogger.instance.installBreadcrumbSink((
          name, {
          category,
          type,
          data,
        }) {
          logs.add(name);
        });
        addTearDown(AppLogger.instance.clearBreadcrumbSink);
        final scope = ProviderContainer(
          overrides: [
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
            hermesMediaPickerProvider.overrideWithValue(picker),
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(
                const ChatEngineCatalog(
                  agents: [
                    ChatAgentEngine(
                      engine: engine,
                      label: 'My agent',
                      availability: ConversationListAvailability.available,
                      canCreateDraft: true,
                    ),
                  ],
                ),
              ),
            ),
            hermesDraftMessageSenderProvider.overrideWithValue((
              container,
              gateway,
              id,
              asset,
              caption,
              current,
            ) async {
              expect(current(), isTrue);
              calls.add((id, caption, asset));
              if (calls.length == 1) await firstSend.future;
              if (calls.length == failureAt && shouldFail) {
                throw StateError('synthetic_queue_refusal');
              }
              return id ?? 42;
            }),
          ],
        );
        final router = GoRouter(
          initialLocation: '/new',
          routes: [
            GoRoute(
              path: '/new',
              builder: (_, _) => const NewAgentChatScreen(engine: engine),
            ),
            GoRoute(
              path: '/chat/:id',
              builder: (_, state) =>
                  Scaffold(body: Text('Saved ${state.pathParameters['id']}')),
            ),
          ],
        );
        addTearDown(() {
          router.dispose();
          scope.dispose();
        });
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: scope,
            child: MaterialApp.router(
              routerConfig: router,
              theme: AppTheme.light,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
            ),
          ),
        );
        await tester.pumpAndSettle();
        final input = tester.widget<HermesChatInput>(
          find.byType(HermesChatInput),
        );
        expect(input.mediaPicker, same(picker));
        final l10n = AppLocalizations.of(
          tester.element(find.byType(HermesChatInput)),
        )!;
        await tester.tap(find.byTooltip(l10n.attachFile));
        await tester.pumpAndSettle();
        expect(calls, isEmpty);
        unawaited(
          showDialog<void>(
            context: tester.element(find.byType(HermesChatInput)),
            builder: (_) => const AlertDialog(content: Text('Covered route')),
          ),
        );
        await tester.pumpAndSettle();
        await expectLater(
          input.onSendMedia!(picker.assets.first, ''),
          throwsStateError,
        );
        expect(calls, isEmpty);
        expect(logs, contains('chat.agent_creation.failed'));
        Navigator.of(tester.element(find.text('Covered route'))).pop();
        await tester.pumpAndSettle();
        // Covering a composer retires its staged vault holds. Pick again on
        // the visible route, exactly as the saved composer requires.
        await tester.tap(find.byTooltip(l10n.attachFile));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(EditableText), 'Private caption');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
        await tester.pump();
        firstSend.complete();
        await tester.pumpAndSettle();
        if (failureAt == 1) {
          expect(find.byType(MediaDraftTray), findsOneWidget);
          expect(
            tester.widget<MediaDraftTray>(find.byType(MediaDraftTray)).drafts,
            hasLength(2),
          );
          expect(
            tester
                .widget<EditableText>(find.byType(EditableText))
                .controller
                .text,
            'Private caption',
          );
          expect(find.text(l10n.failedToSend), findsOneWidget);
          expect(calls.first.$3!.kind, HermesMediaKind.image);
          expect(logs, contains('chat.agent_creation.failed'));
          expect(
            exported.join(),
            contains('errorCode=agent_chat_creation_failed'),
          );
          expect(exported.join(), contains('errorRuntimeType=StateError'));
          expect(exported.join(), isNot(contains('Private caption')));
          expect(exported.join(), isNot(contains('photo.png')));
          shouldFail = false;
          await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
          await tester.pumpAndSettle();
          expect(calls[1].$1, isNull);
          expect(calls[1].$2, 'Private caption');
          expect(calls[1].$3?.version, calls.first.$3?.version);
          expect(find.text('Saved 42'), findsOneWidget);
          await tester.pumpWidget(const SizedBox());
          await tester.pumpAndSettle();
          expect(picker.holds, 0);
          await _drainDraftSave(tester);
          return;
        }
        expect(calls.take(2).map((c) => c.$1), [null, 42]);
        expect(calls.take(2).map((c) => c.$2), ['Private caption', '']);
        if (failSecond) {
          expect(router.routeInformationProvider.value.uri.path, '/new');
          expect(logs, contains('chat.agent_creation.failed'));
          expect(
            tester
                .widget<MediaDraftTray>(find.byType(MediaDraftTray))
                .drafts
                .single
                .label,
            'file2.txt',
          );
          shouldFail = false;
          await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
          await tester.pumpAndSettle();
          expect(calls.last.$1, 42);
          expect(calls.last.$3?.version, calls[1].$3?.version);
        }
        expect(find.text('Saved 42'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        expect(picker.holds, 0);
        await _drainDraftSave(tester);
      },
    );
  }
}

/// The typed caption is kept as the shared new-chat draft; its debounced
/// save outlives the screen.
Future<void> _drainDraftSave(WidgetTester tester) =>
    tester.pump(const Duration(seconds: 1));

final class _Picker implements HermesMediaPickerPort {
  int holds = 0;
  final assets = <HermesStoredMedia>[];
  @override
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport)? onReport,
  }) async {
    final work = <Future<void>>[];
    for (var i = 1; i <= 2; i++) {
      holds++;
      work.add(
        use(
          _capture(
            HermesStoredMedia(
              version: HermesMediaAssetVersion(
                '$i$i$i$i$i$i$i$i-1111-4111-8111-111111111111',
                1,
              ),
              direction: HermesMessageDirection.outbound,
              kind: i == 1 ? HermesMediaKind.image : HermesMediaKind.document,
              mimeType: i == 1 ? 'image/png' : 'text/plain',
              displayName: i == 1 ? 'photo.png' : 'file$i.txt',
              state: HermesMediaAssetState.ready,
              size: 3,
              sha256: null,
              ciphertextSize: null,
              ciphertextSha256: null,
            ),
          ),
        ).whenComplete(() => holds--),
      );
    }
    onReport?.call(const HermesMediaPickReport(accepted: 2, rejected: 0));
    await Future.wait(work);
  }

  HermesStoredMedia _capture(HermesStoredMedia asset) {
    assets.add(asset);
    return asset;
  }

  @override
  Future<Uint8List> readDraftBytes(
    HermesMediaAssetVersion version,
  ) async => base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmM'
    'IQAAAABJRU5ErkJggg==',
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected picker call');
}
