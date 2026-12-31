// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/database/database.dart' show Message;
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart'
    show chatClockProvider;
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_placeholder.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_playback.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_preview_route.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_rich_message_content.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_media_android_export_port.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/shared/widgets/composer/media_file_card.dart';
import 'package:unboundchat/shared/widgets/full_screen_image_view.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_archive_body.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_kind.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_markdown_body.dart';

import '../../fixtures/pdf/pdf_fixtures.dart';
import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import 'chat_image_preview_test.dart' show previewPng, settlePreview;

/// A 24x20 four-quadrant PNG: small enough to keep the fixture literal, and
/// coloured so a golden shows the painted box, its corners and its crop.
final Uint8List _fixturePng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAABgAAAAUCAIAAAAY12rUAAAALElEQVR42mN4P8WLINKLqCCI'
  'GEYNGjVoUBmkoGVBEB0LcyKIRg0aNWhQGQQAvSowRyymrTEAAAAASUVORK5CYII=',
);

/// Serves the fixture bytes, optionally on the test's own schedule.
class _Vault implements HermesMediaVaultPort {
  _Vault({this.hold, this.failure, this.bytes});

  final Uint8List? bytes;

  /// When present the read parks here until the test completes it.
  final Completer<void>? hold;
  final Object? failure;
  int reads = 0;

  @override
  Future<Uint8List> readVerifiedBytes(HermesMediaAssetVersion version) async {
    reads++;
    if (hold != null) await hold!.future;
    if (failure != null) throw failure!;
    return bytes ?? _fixturePng;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No file action in this fixture');
}

/// Leases a temporary file that never yields a path.
///
/// The point is the callback contract around playback, not the native player:
/// the lease parks until the test releases it, so the widget stays on its
/// placeholder and no audio plugin is ever reached.
class _PlaybackVault implements HermesMediaVaultPort {
  Completer<void>? _pending;

  @override
  Future<T> withTemporaryFile<T>({
    HermesMediaAssetVersion? version,
    required String extension,
    required void Function() onCancel,
    required Future<T> Function(String path) action,
  }) async {
    final pending = Completer<void>();
    _pending = pending;
    await pending.future;
    return null as T;
  }

  void finish() => _pending?.complete();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No file action in this fixture');
}

/// Serves arbitrary plaintext, and leases a temporary path on the test's
/// schedule so a preview that holds one can be observed holding it.
class _PreviewVault implements HermesMediaVaultPort {
  _PreviewVault({Uint8List? bytes}) : bytes = bytes ?? Uint8List(0);

  final Uint8List bytes;
  int leases = 0;
  bool leaseReleased = false;

  @override
  Future<Uint8List> readVerifiedBytes(HermesMediaAssetVersion version) async =>
      bytes;

  @override
  Future<T> withTemporaryFile<T>({
    HermesMediaAssetVersion? version,
    required String extension,
    required void Function() onCancel,
    required Future<T> Function(String path) action,
  }) async {
    leases++;
    // The action parks until the preview releases it, exactly as the real
    // lease does: that release is what deletes the plaintext file.
    await action('/leased/subject.$extension');
    leaseReleased = true;
    return null as T;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No file action in this fixture');
}

class _Picker implements HermesMediaPickerPort {
  _Picker({this.view = HermesMediaExportResult.viewed});

  /// What this platform answers when asked to hand the file to another app.
  final HermesMediaExportResult view;
  final List<HermesMediaExportMode> exports = <HermesMediaExportMode>[];

  @override
  Future<HermesMediaExportResult> export({
    required HermesStoredMedia asset,
    required HermesMediaExportMode mode,
    required bool Function() isCurrent,
    HermesMediaExportScope? scope,
    bool promptIfUnconfigured = false,
    void Function(String path)? onSaved,
  }) async {
    exports.add(mode);
    return mode == HermesMediaExportMode.view
        ? view
        : HermesMediaExportResult.saved;
  }

  @override
  bool get canExport => true;
  @override
  bool get canSave => true;
  @override
  bool get canShare => true;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No picker action in this fixture');
}

HermesStoredMedia _media({
  HermesMediaKind kind = HermesMediaKind.image,
  int? size = 1024 * 1024,
  HermesMessageDirection direction = HermesMessageDirection.inbound,
  HermesMediaAssetState state = HermesMediaAssetState.ready,
  String displayName = 'openai_codex_gpt-image-2-medium.png',
  String? mimeType,
  HermesMediaAssetVersion version = const HermesMediaAssetVersion(
    '22222222-2222-4222-8222-222222222222',
    1,
  ),
  DateTime? firstPlayedAt,
}) => HermesStoredMedia(
  version: version,
  firstPlayedAt: firstPlayedAt,
  direction: direction,
  kind: kind,
  mimeType:
      mimeType ??
      (kind == HermesMediaKind.image ? 'image/png' : 'application/pdf'),
  displayName: displayName,
  state: state,
  size: size,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

Message _message(
  String content, {
  int id = 7,
  MessageRole role = MessageRole.assistant,
}) => Message(
  id: id,
  conversationId: 3,
  content: content,
  role: role,
  status: MessageStatus.sent,
  createdAt: DateTime(2026, 9, 18, 22, 52),
  webSearchUsed: false,
  localRevision: 1,
  pendingSync: false,
  isDeleted: false,
);

HermesConversationMessage _rich(
  String content, {
  int id = 7,
  MessageRole role = MessageRole.assistant,
  bool replyable = false,
  HermesTextFormat textFormat = HermesTextFormat.plain,
}) => HermesConversationMessage(
  message: _message(content, id: id, role: role),
  textFormat: textFormat,
  reply: null,
  reactions: const [],
  // The transcript only offers `Reply` for a message the relay can address.
  relayBinding: replyable
      ? HermesRelayMessageBinding(relayMessageId: 'relay-$id')
      : null,
);

List<Override> _overrides({
  required HermesMediaVaultPort? vault,
  required HermesStoredMedia? asset,
  HermesMediaPickerPort? picker,
  List<HermesMediaAssetVersion>? played,
  Stream<HermesStoredMedia?>? media,
}) => [
  // Match the day the PNGs were captured. Both this and createdAt are local
  // dates, so the label stays YESTERDAY in every host time zone.
  chatClockProvider.overrideWithValue(() => DateTime(2026, 9, 19, 12)),
  hermesMediaVaultProvider.overrideWithValue(vault),
  hermesMediaPickerProvider.overrideWithValue(picker),
  hermesMessageMediaProvider.overrideWith(
    (ref, id) => media ?? Stream.value(asset),
  ),
  // The real write needs a database; every fixture records the call instead.
  hermesMarkMediaPlayedProvider.overrideWithValue((version) async {
    played?.add(version);
  }),
];

Widget _transcript(
  List<HermesConversationMessage> entries, {
  required List<Override> overrides,
  Size size = const Size(412, 892),
  Map<int, HermesMessageDelivery> deliveries = const {},
  bool canReply = false,
  ValueChanged<HermesConversationMessage>? onReply,
}) => createTestApp(
  overrides: overrides,
  child: MediaQuery(
    data: MediaQueryData(size: size, disableAnimations: true),
    child: Scaffold(
      body: SizedBox(
        width: size.width,
        height: size.height,
        child: HermesMessageHistory(
          messages: entries.map((entry) => entry.message).toList(),
          richMessages: entries,
          deliveryByMessageId: deliveries,
          controller: HermesMessageHistoryController(),
          mediaEnabled: true,
          canReply: canReply,
          onReply: onReply,
        ),
      ),
    ),
  ),
);

void main() {
  setUp(initTestPreferences);

  for (final (label, decline, replacement) in [
    ('Retry', false, null),
    ('Skip this file', true, null),
    ('Retry', false, 4),
  ]) {
    final change = replacement == null ? 'disposal' : 'conversation change';
    testWidgets('pending media $label cancels its deadline on $change', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final conversation = ValueNotifier<int?>(3);
      addTearDown(conversation.dispose);
      final file = HermesPendingMediaFile(
        receiptId: 91,
        transferFence: 7,
        gatewayId: 'synthetic-recipient-gateway',
        asset: _media(state: HermesMediaAssetState.unavailable),
      );
      final hold = Completer<void>();
      bool Function()? originalCaller;
      var calls = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            hermesPendingMediaProvider(
              3,
            ).overrideWith((ref) => Stream.value([file])),
            hermesPendingMediaProvider(
              4,
            ).overrideWith((ref) => Stream.value([])),
            hermesPendingMediaActionProvider.overrideWithValue((
              actual,
              declined, {
              callerIsCurrent,
            }) {
              calls++;
              expect(actual, same(file));
              expect(declined, decline);
              originalCaller = callerIsCurrent;
              return hold.future;
            }),
          ],
          child: Scaffold(
            body: ValueListenableBuilder<int?>(
              valueListenable: conversation,
              builder: (_, id, _) => id == null
                  ? const Text('Chat without pending media')
                  : HermesPendingMedia(conversationId: id),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final deadlines = <Timer>[];
      await runZoned(
        () => tester.tap(find.text(label)),
        zoneSpecification: ZoneSpecification(
          createTimer: (_, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration == InteractionBudgets.network) deadlines.add(timer);
            return timer;
          },
        ),
      );
      await tester.pump();
      expect(calls, 1);
      expect(originalCaller!(), isTrue);
      expect(deadlines.single.isActive, isTrue);

      final bubble = find.byType(HermesPendingMedia);
      final state = tester.state(bubble);
      conversation.value = replacement;
      await tester.pump();
      if (replacement == null) {
        expect(bubble, findsNothing);
      } else {
        expect(tester.state(bubble), same(state));
        expect(tester.widget<HermesPendingMedia>(bubble).conversationId, 4);
      }
      expect(originalCaller!(), isFalse);
      expect(hold.isCompleted, isFalse);
      expect(
        deadlines.single.isActive,
        isFalse,
        reason: 'The old UI deadline must stop while the action is held.',
      );

      // Exercise late success, failure and the real recipient fence with the
      // chat still open. The fenced call exits before reaching a transport.
      const privateError = 'synthetic private action error';
      if (decline) {
        hold.completeError(StateError(privateError));
      } else if (replacement != null) {
        final action = ProviderContainer.test().read(
          hermesPendingMediaActionProvider,
        );
        hold.complete(action(file, decline, callerIsCurrent: originalCaller));
      } else {
        hold.complete();
      }
      await tester.pump();
      expect(find.text('File unavailable'), findsNothing);
      expect(tester.takeException(), isNull);
      expect(calls, 1);
      final failures = logs.where(
        (line) =>
            line.contains('event=${LogEvents.storageHermesMediaDegraded.id} '),
      );
      expect(failures, hasLength(decline ? 1 : 0));
      if (decline) {
        expect(
          failures.single,
          contains('errorCode=${AppErrorCode.operationInvalidState}'),
        );
      }
      expect(logs.join('\n'), isNot(contains(privateError)));
      final lateResult = logs.where(
        (line) => line.contains('phase=after_ui_wait'),
      );
      expect(lateResult, hasLength(1));
      final expectedEvent = decline
          ? LogEvents.storageHermesMediaDegraded
          : replacement != null
          ? LogEvents.performanceBoundedOperationCancelled
          : LogEvents.uiHermesChatActionOk;
      expect(lateResult.single, contains('event=${expectedEvent.id} '));
      if (replacement != null) {
        expect(
          lateResult.single,
          contains('errorCode=${AppErrorCode.asyncOperationCancelled}'),
        );
      }
    });
  }

  for (final change in [
    'none',
    'nested-cover-return',
    'background-return',
    'account-A-B-A',
  ]) {
    testWidgets(
      'recipient retry directly captures its original UI owner: $change',
      (tester) async {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        final rootNavigator = NavigatorObserver();
        final nestedNavigator = GlobalKey<NavigatorState>();
        final identityA = LocalDataIdentity.authenticated(
          'synthetic-recipient-A',
        );
        final identityB = LocalDataIdentity.authenticated(
          'synthetic-recipient-B',
        );
        final file = HermesPendingMediaFile(
          receiptId: 91,
          transferFence: 7,
          gatewayId: 'synthetic-recipient-gateway',
          asset: _media(state: HermesMediaAssetState.unavailable),
        );
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        var calls = 0;
        var settled = false;
        bool Function()? originalCurrent;
        late ProviderContainer container;
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              hermesPendingMediaProvider(
                3,
              ).overrideWith((ref) => Stream.value([file])),
              hermesPendingMediaActionProvider.overrideWithValue((
                actual,
                decline, {
                callerIsCurrent,
              }) async {
                calls++;
                expect(identical(actual, file), isTrue);
                expect(decline, isFalse);
                expect(actual.asset.version, file.asset.version);
                expect(actual.receiptId, 91);
                expect(actual.transferFence, 7);
                originalCurrent = callerIsCurrent;
                expect(callerIsCurrent, isNotNull);
                expect(callerIsCurrent!(), isTrue);
                await release.future;
                settled = true;
              }),
            ],
            child: Builder(
              builder: (context) {
                container = ProviderScope.containerOf(context, listen: false);
                return Navigator(
                  key: nestedNavigator,
                  onGenerateRoute: (_) => MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(
                      body: HermesPendingMedia(conversationId: 3),
                    ),
                  ),
                );
              },
            ),
            navigatorObservers: [rootNavigator],
          ),
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identityA);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Retry'));
        await tester.pump();
        expect(calls, 1);
        expect(find.byType(AlertDialog), findsNothing);
        expect(settled, isFalse);
        if (change == 'nested-cover-return') {
          // Cover the outer parent while the nested child's own route stays current.
          final root = rootNavigator.navigator!;
          unawaited(
            root.push<void>(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('Foreign')),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(nestedNavigator.currentState, isNotNull);
          expect(find.text('Foreign'), findsOneWidget);
          root.pop();
          await tester.pumpAndSettle();
        } else if (change == 'background-return') {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.hidden,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.hidden,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
        } else if (change == 'account-A-B-A') {
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(identityB);
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(identityA);
          await tester.pump();
        }
        expect(originalCurrent!(), change == 'none');
        release.complete();
        await tester.pump();
        expect(settled, isTrue);
        expect(calls, 1);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  }

  testWidgets('the media golden fixture keeps its September 19 day label', (
    tester,
  ) async {
    await tester.pumpWidget(
      _transcript([
        _rich(''),
      ], overrides: _overrides(vault: _Vault(), asset: _media())),
    );
    await tester.pumpAndSettle();
    expect(find.text('YESTERDAY'), findsOneWidget);
  });

  testWidgets('an empty-caption picture keeps a Reply-only action row', (
    tester,
  ) async {
    HermesConversationMessage? replied;
    await tester.pumpWidget(
      _transcript(
        [_rich('', replyable: true)],
        overrides: _overrides(
          vault: _Vault(),
          asset: _media(),
          picker: _Picker(),
        ),
        canReply: true,
        onReply: (message) => replied = message,
      ),
    );
    await tester.pumpAndSettle();

    // Exactly one Hermes block, and the picture inside it, under the header.
    expect(find.text('Hermes'), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
    expect(
      tester.getTopLeft(find.byType(Image)).dy,
      greaterThan(tester.getTopLeft(find.text('Hermes')).dy),
    );
    // No empty text body — but the picture is still a message you can reply to.
    expect(find.byType(HermesRichMessageContent), findsNothing);
    expect(find.byType(HermesMessageActions), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-reply-7')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('hermes-reply-7')));
    await tester.pumpAndSettle();
    expect(replied?.message.id, 7);
    // Nothing to copy, and the row's Share only ever shares message text.
    expect(find.byKey(const ValueKey('hermes-copy-7')), findsNothing);
    expect(find.byKey(const ValueKey('hermes-share-text-7')), findsNothing);
  });

  testWidgets('a picture without a reply host renders no action row at all', (
    tester,
  ) async {
    await tester.pumpWidget(
      _transcript(
        [_rich('')],
        overrides: _overrides(
          vault: _Vault(),
          asset: _media(),
          picker: _Picker(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(Image), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-reply-7')), findsNothing);
    expect(find.byKey(const ValueKey('hermes-copy-7')), findsNothing);
    expect(find.byKey(const ValueKey('hermes-share-text-7')), findsNothing);
  });

  testWidgets('user image sits above and outside the gradient text bubble', (
    tester,
  ) async {
    await tester.pumpWidget(
      _transcript(
        [_rich('My caption', role: MessageRole.user)],
        overrides: _overrides(
          vault: _Vault(),
          asset: _media(direction: HermesMessageDirection.outbound),
          picker: _Picker(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final image = find.byType(Image);
    final bubble = find.byWidgetPredicate(
      (widget) =>
          widget is Container &&
          widget.decoration is BoxDecoration &&
          (widget.decoration! as BoxDecoration).gradient != null,
    );
    expect(image, findsOneWidget);
    expect(bubble, findsOneWidget);
    expect(find.descendant(of: bubble, matching: image), findsNothing);
    expect(
      find.descendant(of: bubble, matching: find.text('My caption')),
      findsOneWidget,
    );
    expect(
      tester.getBottomLeft(image).dy,
      lessThanOrEqualTo(tester.getTopLeft(bubble).dy),
    );
  });

  testWidgets('a caption is rendered once, under the picture, with actions', (
    tester,
  ) async {
    const caption = 'Тестовое изображение — сиба-ину в японском саду';
    await tester.pumpWidget(
      _transcript(
        [_rich(caption)],
        overrides: _overrides(
          vault: _Vault(),
          asset: _media(),
          picker: _Picker(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final text = find.text(caption);
    expect(text, findsOneWidget);
    expect(
      tester.getTopLeft(text).dy,
      greaterThan(tester.getTopLeft(find.byType(Image)).dy),
    );
    expect(find.byType(HermesRichMessageContent), findsNothing);
    expect(find.byType(HermesMessageActions), findsOneWidget);
  });

  testWidgets('a Markdown caption renders as Markdown in the transcript', (
    tester,
  ) async {
    await tester.pumpWidget(
      _transcript(
        [_rich('A **bold** caption', textFormat: HermesTextFormat.markdown)],
        overrides: _overrides(
          vault: _Vault(),
          asset: _media(),
          picker: _Picker(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // The transcript hands the message's own format to the media bubble.
    final caption = tester.widget<TextBubble>(find.byType(TextBubble));
    expect(caption.message, isNull);
    expect(caption.content, 'A **bold** caption');
    expect(find.textContaining('**', findRichText: true), findsNothing);
    expect(find.textContaining('bold', findRichText: true), findsWidgets);
  });

  testWidgets('a picture shows no name; a document becomes one file card', (
    tester,
  ) async {
    const name = 'openai_codex_gpt-image-2-medium.png';
    await tester.pumpWidget(
      _transcript(
        [_rich('')],
        overrides: _overrides(
          vault: _Vault(),
          asset: _media(displayName: name),
          picker: _Picker(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(name), findsNothing);
    expect(find.byType(MediaFileCard), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      _transcript(
        [_rich('')],
        overrides: _overrides(
          vault: _Vault(),
          asset: _media(
            kind: HermesMediaKind.document,
            displayName: 'test-document.pdf',
            size: 2048,
          ),
          picker: _Picker(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(MediaFileCard), findsOneWidget);
    expect(find.text('test-document.pdf'), findsOneWidget);
    // The size, next to the type.
    expect(find.text('PDF · 2.0 KB'), findsOneWidget);
    expect(
      tester.widget<MediaFileCard>(find.byType(MediaFileCard)).icon,
      AppIcons.filePdf,
    );
    // No kind keeps a loose row of text buttons under it any more.
    expect(find.widgetWithText(TextButton, 'Save to device'), findsNothing);
    expect(find.widgetWithText(TextButton, 'Share'), findsNothing);
  });

  testWidgets('outbound voice shows sending until delivery settles', (
    tester,
  ) async {
    final vault = _Vault();
    final asset = _media(
      kind: HermesMediaKind.voice,
      direction: HermesMessageDirection.outbound,
    );
    Future<void> show(HermesMessageDeliveryStatus status) async {
      await tester.pumpWidget(
        _transcript(
          [_rich('', role: MessageRole.user)],
          overrides: _overrides(vault: vault, asset: asset),
          deliveries: {
            7: HermesMessageDelivery(
              localMessageId: 7,
              status: status,
              canRetry: false,
              canCancel: false,
            ),
          },
        ),
      );
      await tester.pumpAndSettle();
    }

    await show(HermesMessageDeliveryStatus.sending);
    expect(find.text('Sending...'), findsOneWidget);
    expect(find.text('0:00'), findsNothing);
    expect(find.text('--:--'), findsNothing);
    expect(find.byTooltip('Play'), findsNothing);
    await show(HermesMessageDeliveryStatus.sent);
    expect(find.text('Sending...'), findsNothing);
    expect(find.byTooltip('Play'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a voice message is the player alone — no name, no buttons', (
    tester,
  ) async {
    const name = 'message.wav';
    await tester.pumpWidget(
      _transcript(
        [_rich('')],
        overrides: _overrides(
          vault: _Vault(),
          asset: _media(kind: HermesMediaKind.voice, displayName: name),
          picker: _Picker(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(HermesMediaPlayback), findsOneWidget);
    expect(find.byType(AudioMessagePlaceholder), findsOneWidget);
    // The file name must not appear at all.
    expect(find.text(name), findsNothing);
    expect(find.byType(MediaFileCard), findsNothing);
    expect(find.widgetWithText(TextButton, 'Save to device'), findsNothing);
    expect(find.widgetWithText(TextButton, 'Share'), findsNothing);
    // The redundant second stop control is gone with them.
    expect(find.widgetWithText(TextButton, 'Stop'), findsNothing);
  });

  testWidgets('a long press on the player offers the same two actions', (
    tester,
  ) async {
    final picker = _Picker();
    await tester.pumpWidget(
      _transcript(
        [_rich('')],
        overrides: _overrides(
          vault: _Vault(),
          asset: _media(
            kind: HermesMediaKind.voice,
            displayName: 'message.wav',
          ),
          picker: picker,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(
      find.byKey(const ValueKey('hermes-media-playback-7')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Save to device'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    await tester.tap(find.text('Share'));
    await tester.pumpAndSettle();
    expect(picker.exports, [HermesMediaExportMode.share]);
  });

  /// A file with no in-app body, so these cases still describe the hand-off.
  Widget fileTranscript(_Picker picker) => _transcript(
    [_rich('')],
    overrides: _overrides(
      vault: _Vault(),
      asset: _media(
        kind: HermesMediaKind.document,
        displayName: 'firmware.bin',
        mimeType: 'application/octet-stream',
        size: 2048,
      ),
      picker: picker,
    ),
  );

  /// A multi-frame press, the way a thumb actually taps.
  Future<void> tapCard(WidgetTester tester, Finder card) async {
    final gesture = await tester.startGesture(tester.getCenter(card));
    await tester.pump(const Duration(milliseconds: 40));
    await tester.pump(const Duration(milliseconds: 40));
    await gesture.up();
    await tester.pumpAndSettle();
  }

  /// The same press, for a destination that keeps a spinner running: a
  /// preview that is still loading never settles, and must not be waited on.
  Future<void> tapCardFrames(WidgetTester tester, Finder card) async {
    final gesture = await tester.startGesture(tester.getCenter(card));
    await tester.pump(const Duration(milliseconds: 40));
    await tester.pump(const Duration(milliseconds: 40));
    await gesture.up();
    for (var frame = 0; frame < 16; frame++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  testWidgets('tapping a file card offers it to another app, not the menu', (
    tester,
  ) async {
    final picker = _Picker();
    await tester.pumpWidget(fileTranscript(picker));
    await tester.pumpAndSettle();

    await tapCard(tester, find.byKey(const ValueKey('hermes-media-file-7')));
    expect(picker.exports, [HermesMediaExportMode.view]);
    expect(find.text('Save to device'), findsNothing);
    expect(find.text('Share'), findsNothing);
  });

  testWidgets('a tap falls back to the menu where nothing can open the file', (
    tester,
  ) async {
    final picker = _Picker(view: HermesMediaExportResult.noHandler);
    await tester.pumpWidget(fileTranscript(picker));
    await tester.pumpAndSettle();

    final card = find.byKey(const ValueKey('hermes-media-file-7'));
    await tapCard(tester, card);
    expect(find.text('Save to device'), findsOneWidget);
    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();
    expect(picker.exports, [
      HermesMediaExportMode.view,
      HermesMediaExportMode.save,
    ]);
  });

  testWidgets('a long press on a file card still opens the menu', (
    tester,
  ) async {
    final picker = _Picker();
    await tester.pumpWidget(fileTranscript(picker));
    await tester.pumpAndSettle();

    await tester.longPress(find.byKey(const ValueKey('hermes-media-file-7')));
    await tester.pumpAndSettle();
    expect(find.text('Save to device'), findsOneWidget);
    await tester.tap(find.text('Share'));
    await tester.pumpAndSettle();
    expect(picker.exports, [HermesMediaExportMode.share]);
  });

  group('in-app previews', () {
    Widget previewTranscript({
      required HermesStoredMedia asset,
      required HermesMediaVaultPort vault,
      required _Picker picker,
    }) => _transcript([
      _rich(''),
    ], overrides: _overrides(vault: vault, asset: asset, picker: picker));

    HermesStoredMedia file(String name, String mimeType, {int size = 4096}) =>
        _media(
          kind: HermesMediaKind.document,
          displayName: name,
          mimeType: mimeType,
          size: size,
        );

    Uint8List zipBytes() {
      final archive = Archive()
        ..add(ArchiveFile.bytes('readme.txt', utf8.encode('hello')));
      return ZipEncoder().encodeBytes(archive);
    }

    testWidgets('a Markdown card opens the preview instead of another app', (
      tester,
    ) async {
      final picker = _Picker();
      final vault = _PreviewVault(
        bytes: Uint8List.fromList(utf8.encode('# Notes\n\nbody text')),
      );
      await tester.pumpWidget(
        previewTranscript(
          asset: file('notes.md', 'text/markdown'),
          vault: vault,
          picker: picker,
        ),
      );
      await tester.pumpAndSettle();

      await tapCard(tester, find.byKey(const ValueKey('hermes-media-file-7')));
      expect(find.byType(HermesMediaPreviewRoute), findsOneWidget);
      expect(find.byType(MediaPreviewMarkdownBody), findsOneWidget);
      expect(find.text('notes.md'), findsWidgets);
      // The whole point: no hand-off to another app happened.
      expect(picker.exports, isEmpty);

      await tester.tap(find.byKey(const ValueKey('media-preview-close')));
      await tester.pumpAndSettle();
      expect(find.byType(HermesMediaPreviewRoute), findsNothing);
      expect(picker.exports, isEmpty);
    });

    testWidgets('a Markdown link opens through the chat link path', (
      tester,
    ) async {
      const channel = MethodChannel('plugins.flutter.io/url_launcher');
      final launcherCalls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        launcherCalls.add(call);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      const url = 'https://example.com/release-notes';
      final picker = _Picker();
      await tester.pumpWidget(
        previewTranscript(
          asset: file('notes.md', 'text/markdown'),
          vault: _PreviewVault(
            bytes: Uint8List.fromList(
              utf8.encode('# Notes\n\nSee [the release notes]($url).'),
            ),
          ),
          picker: picker,
        ),
      );
      await tester.pumpAndSettle();
      await tapCard(tester, find.byKey(const ValueKey('hermes-media-file-7')));
      expect(find.byType(MediaPreviewMarkdownBody), findsOneWidget);

      await tester.tap(
        find.textContaining('the release notes', findRichText: true).first,
      );
      await tester.pumpAndSettle();

      // The same single launch as a link inside a message: like the Links
      // chips, neither asks canLaunchUrl first.
      expect(launcherCalls.map((call) => call.method), ['launch']);
      expect(launcherCalls.last.arguments, containsPair('url', url));
      // Opening a link is not a hand-off of the file itself.
      expect(picker.exports, isEmpty);
      expect(find.byType(HermesMediaPreviewRoute), findsOneWidget);
    });

    testWidgets('a zip card lists the archive without extracting it', (
      tester,
    ) async {
      final picker = _Picker();
      await tester.pumpWidget(
        previewTranscript(
          asset: file('sources.zip', 'application/zip'),
          vault: _PreviewVault(bytes: zipBytes()),
          picker: picker,
        ),
      );
      await tester.pumpAndSettle();

      // Pumping fake time cannot complete compute's real isolate work. Keep
      // the event loop running until the archive body replaces the spinner.
      await tester.runAsync(() async {
        await tapCardFrames(
          tester,
          find.byKey(const ValueKey('hermes-media-file-7')),
        );
        await (() async {
          while (find.byType(MediaPreviewArchiveBody).evaluate().isEmpty) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump();
          }
        })().timeout(const Duration(seconds: 10));
      });
      await tester.pumpAndSettle();
      expect(find.byType(MediaPreviewArchiveBody), findsOneWidget);
      expect(find.text('readme.txt'), findsOneWidget);
      expect(picker.exports, isEmpty);
    });

    testWidgets('a PDF card opens the preview route', (tester) async {
      final picker = _Picker();
      await tester.pumpWidget(
        previewTranscript(
          asset: file('report.pdf', 'application/pdf'),
          vault: _PreviewVault(bytes: pdfTwoPagesDeclaringHundred()),
          picker: picker,
        ),
      );
      await tester.pumpAndSettle();

      // The shipped engine is real PDFium on its own worker isolate, which
      // fake time cannot advance: keep the event loop running until the
      // page counter replaces the spinner.
      await tester.runAsync(() async {
        await tapCardFrames(
          tester,
          find.byKey(const ValueKey('hermes-media-file-7')),
        );
        await (() async {
          while (find.text('1 of 2').evaluate().isEmpty) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump();
          }
        })().timeout(const Duration(seconds: 10));
      });
      expect(find.byType(HermesMediaPreviewRoute), findsOneWidget);
      expect(picker.exports, isEmpty);
      // PDFium's page tree, not the outline's `/Count 100` (chatapp-2rxke).
      expect(find.text('1 of 2'), findsOneWidget);
    });

    testWidgets('a video card holds a lease, and closing releases it', (
      tester,
    ) async {
      final picker = _Picker();
      final vault = _PreviewVault();
      await tester.pumpWidget(
        previewTranscript(
          asset: _media(
            kind: HermesMediaKind.video,
            displayName: 'clip.mp4',
            mimeType: 'video/mp4',
            size: 4096,
          ),
          vault: vault,
          picker: picker,
        ),
      );
      await tester.pumpAndSettle();

      await tapCard(tester, find.byKey(const ValueKey('hermes-media-file-7')));
      expect(find.byType(HermesMediaPreviewRoute), findsOneWidget);
      expect(vault.leases, 1);
      expect(vault.leaseReleased, isFalse);

      await tester.tap(find.byKey(const ValueKey('media-preview-close')));
      await tester.pumpAndSettle();
      expect(find.byType(HermesMediaPreviewRoute), findsNothing);
      // The plaintext file only exists for as long as the preview does.
      expect(vault.leaseReleased, isTrue);
      expect(picker.exports, isEmpty);
    });

    testWidgets('a type with no preview keeps exactly the old behaviour', (
      tester,
    ) async {
      final picker = _Picker(view: HermesMediaExportResult.noHandler);
      await tester.pumpWidget(
        previewTranscript(
          asset: file('firmware.bin', 'application/octet-stream'),
          vault: _PreviewVault(),
          picker: picker,
        ),
      );
      await tester.pumpAndSettle();

      await tapCard(tester, find.byKey(const ValueKey('hermes-media-file-7')));
      expect(find.byType(HermesMediaPreviewRoute), findsNothing);
      expect(picker.exports, [HermesMediaExportMode.view]);
      expect(find.text('Save to device'), findsOneWidget);
    });

    testWidgets('a file too large for a preview keeps the old behaviour', (
      tester,
    ) async {
      final picker = _Picker();
      await tester.pumpWidget(
        previewTranscript(
          asset: file(
            'huge.txt',
            'text/plain',
            size: mediaPreviewTextMaximumBytes + 1,
          ),
          vault: _PreviewVault(),
          picker: picker,
        ),
      );
      await tester.pumpAndSettle();

      await tapCard(tester, find.byKey(const ValueKey('hermes-media-file-7')));
      expect(find.byType(HermesMediaPreviewRoute), findsNothing);
      expect(picker.exports, [HermesMediaExportMode.view]);
    });

    testWidgets('a preview that cannot decode offers the hand-off it '
        'replaced', (tester) async {
      final picker = _Picker(view: HermesMediaExportResult.noHandler);
      await tester.pumpWidget(
        previewTranscript(
          asset: file('notes.txt', 'text/plain'),
          // A NUL in the head: text by its declared type, binary in fact.
          vault: _PreviewVault(
            bytes: Uint8List.fromList([0x4d, 0x5a, 0x00, 0x90]),
          ),
          picker: picker,
        ),
      );
      await tester.pumpAndSettle();

      await tapCard(tester, find.byKey(const ValueKey('hermes-media-file-7')));
      expect(
        find.byKey(const ValueKey('hermes-media-preview-unavailable')),
        findsOneWidget,
      );
      expect(picker.exports, isEmpty);

      await tester.tap(
        find.byKey(const ValueKey('hermes-media-preview-hand-off')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(HermesMediaPreviewRoute), findsNothing);
      expect(picker.exports, [HermesMediaExportMode.view]);
      expect(find.text('Save to device'), findsOneWidget);
    });

    testWidgets('a long press on a previewable card still opens the menu', (
      tester,
    ) async {
      final picker = _Picker();
      await tester.pumpWidget(
        previewTranscript(
          asset: file('notes.md', 'text/markdown'),
          vault: _PreviewVault(
            bytes: Uint8List.fromList(utf8.encode('# Notes')),
          ),
          picker: picker,
        ),
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.byKey(const ValueKey('hermes-media-file-7')));
      await tester.pumpAndSettle();
      expect(find.byType(HermesMediaPreviewRoute), findsNothing);
      expect(find.text('Save to device'), findsOneWidget);
      await tester.tap(find.text('Share'));
      await tester.pumpAndSettle();
      expect(picker.exports, [HermesMediaExportMode.share]);
    });
  });

  testWidgets('the first play is reported once and a replay is silent', (
    tester,
  ) async {
    var plays = 0;
    final vault = _PlaybackVault();
    await tester.pumpWidget(
      createTestApp(
        overrides: _overrides(
          vault: vault,
          asset: _media(
            kind: HermesMediaKind.voice,
            displayName: 'message.wav',
          ),
          picker: _Picker(),
        ),
        child: Scaffold(
          body: HermesMediaBubble(
            localMessageId: 7,
            onFirstPlay: (_) => plays++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(plays, 0);

    await tester.tap(find.byTooltip('Play'));
    await tester.pump();
    expect(plays, 1);

    // The lease action never settles in this fixture, so the second tap is
    // refused as busy; complete it and play again to prove the silence is the
    // "first play only" rule and not the refusal.
    vault.finish();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Play'));
    await tester.pump();
    expect(plays, 1);
    vault.finish();
    await tester.pumpAndSettle();
  });

  testWidgets('Hermes landscape keeps its real shape', (tester) async {
    final bytes = (await tester.runAsync(() => previewPng(1600, 900)))!;
    await tester.pumpWidget(
      createTestApp(
        overrides: _overrides(
          vault: _Vault(bytes: bytes),
          asset: _media(),
          picker: _Picker(),
        ),
        child: const Scaffold(body: HermesMediaBubble(localMessageId: 7)),
      ),
    );
    await tester.pumpAndSettle();
    await settlePreview(tester);
    final size = tester.getSize(
      find.byKey(const ValueKey('hermes-media-image-7')),
    );
    expect(size.width, 280);
    expect(size.height, closeTo(157.5, 1));
  });

  for (final format in HermesTextFormat.values) {
    testWidgets('caption format ${format.name}', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: _overrides(
            vault: _Vault(),
            asset: _media(),
            picker: _Picker(),
          ),
          child: Scaffold(
            body: SelectionArea(
              child: HermesMediaBubble(
                localMessageId: 7,
                caption: '**bold**',
                captionFormat: format,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final caption = find.byKey(const ValueKey('hermes-media-caption-7'));
      expect(caption, findsOneWidget);
      if (format == HermesTextFormat.plain) {
        expect(find.text('**bold**'), findsOneWidget);
      } else {
        expect(find.text('**bold**'), findsNothing);
        final rich = tester.widgetList<RichText>(
          find.descendant(of: caption, matching: find.byType(RichText)),
        );
        var bold = false;
        void visit(InlineSpan span, [FontWeight? inherited]) {
          if (span is TextSpan) {
            final weight = span.style?.fontWeight ?? inherited;
            if (span.text == 'bold' && weight == FontWeight.bold) {
              bold = true;
            }
            for (final child in span.children ?? <InlineSpan>[]) {
              visit(child, weight);
            }
          }
        }

        for (final text in rich) {
          expect(text.text.toPlainText(), isNot(contains('**')));
          visit(text.text);
        }
        expect(bold, isTrue);
      }
    });
  }

  testWidgets('the picture has rounded corners and stays inside its column', (
    tester,
  ) async {
    for (final width in <double>[320, 900]) {
      await tester.pumpWidget(
        _transcript(
          [_rich('')],
          overrides: _overrides(
            vault: _Vault(),
            asset: _media(),
            picker: _Picker(),
          ),
          size: Size(width, 892),
        ),
      );
      await tester.pumpAndSettle();

      final clip = find.ancestor(
        of: find.byType(Image),
        matching: find.byType(ClipRRect),
      );
      expect(clip, findsOneWidget, reason: 'width $width');
      expect(tester.widget<ClipRRect>(clip).borderRadius, AppRadius.rM);
      final painted = tester.getSize(find.byType(Image));
      expect(painted.width, lessThanOrEqualTo(hermesMediaBubbleImageWidth));
      expect(painted.width, lessThanOrEqualTo(width));
      expect(painted.height, lessThanOrEqualTo(hermesMediaBubbleImageHeight));
    }
  });

  testWidgets('the size gate decides who appears without being asked', (
    tester,
  ) async {
    Future<void> pump(int? size, HermesMessageDirection direction) async {
      // A fresh scope per case: a replaced provider override is not a reason
      // for an already-resolved family entry to be recomputed.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        _transcript(
          [_rich('')],
          overrides: _overrides(
            vault: _Vault(),
            asset: _media(size: size, direction: direction),
            picker: _Picker(),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await pump(1024 * 1024, HermesMessageDirection.inbound);
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('Tap to view'), findsNothing);

    await pump(12 * 1024 * 1024, HermesMessageDirection.inbound);
    expect(find.text('Tap to view'), findsOneWidget);
    expect(find.byType(Image), findsNothing);

    await pump(null, HermesMessageDirection.inbound);
    expect(find.text('Tap to view'), findsOneWidget);

    // The sender's own picture came from this device: no gate at all.
    await pump(20 * 1024 * 1024, HermesMessageDirection.outbound);
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('Tap to view'), findsNothing);
  });

  testWidgets('a failed automatic read stays quiet and offers a retry', (
    tester,
  ) async {
    await tester.pumpWidget(
      _transcript(
        [_rich('')],
        overrides: _overrides(
          vault: _Vault(failure: const HermesMediaUnavailableException()),
          asset: _media(),
          picker: _Picker(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Failed to load image'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.byKey(const ValueKey('hermes-media-retry-7')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('disposing mid-read and swapping the vault yield no bytes', (
    tester,
  ) async {
    final hold = Completer<void>();
    final vault = _Vault(hold: hold);
    await tester.pumpWidget(
      _transcript(
        [_rich('')],
        overrides: _overrides(vault: vault, asset: _media(), picker: _Picker()),
      ),
    );
    await tester.pumpAndSettle();
    expect(vault.reads, 1);
    expect(find.byType(Image), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    hold.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // A second bubble against a vault that is swapped out mid-read shows the
    // reserved box, never the old vault's plaintext.
    final second = Completer<void>();
    final swapped = _Vault(hold: second);
    await tester.pumpWidget(
      _transcript(
        [_rich('')],
        overrides: _overrides(
          vault: swapped,
          asset: _media(),
          picker: _Picker(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      _transcript(
        [_rich('')],
        overrides: _overrides(
          vault: _Vault(hold: Completer<void>()),
          asset: _media(),
          picker: _Picker(),
        ),
      ),
    );
    second.complete();
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('tapping the picture opens the viewer; long press offers save', (
    tester,
  ) async {
    final picker = _Picker();
    await tester.pumpWidget(
      _transcript(
        [_rich('')],
        overrides: _overrides(vault: _Vault(), asset: _media(), picker: picker),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('hermes-media-image-7')));
    await tester.pumpAndSettle();
    expect(find.byType(FullScreenImageView), findsOneWidget);
    expect(find.byType(InteractiveViewer), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('full-screen-image-share')));
    await tester.pumpAndSettle();
    expect(find.byType(FullScreenImageView), findsNothing);
    expect(picker.exports, [HermesMediaExportMode.share]);

    await tester.longPress(find.byKey(const ValueKey('hermes-media-image-7')));
    await tester.pumpAndSettle();
    expect(find.text('Save to device'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();
    expect(picker.exports, [
      HermesMediaExportMode.share,
      HermesMediaExportMode.save,
    ]);
  });

  group('the not-played marker', () {
    const dot = 'hermes-media-unplayed-22222222-2222-4222-8222-222222222222';

    Widget voiceBubble({
      required List<HermesMediaAssetVersion> played,
      required _PlaybackVault vault,
      DateTime? firstPlayedAt,
      HermesMessageDirection direction = HermesMessageDirection.inbound,
      ValueChanged<HermesMediaAssetVersion>? onFirstPlay,
    }) => createTestApp(
      overrides: _overrides(
        vault: vault,
        asset: _media(
          kind: HermesMediaKind.voice,
          displayName: 'message.wav',
          direction: direction,
          firstPlayedAt: firstPlayedAt,
        ),
        picker: _Picker(),
        played: played,
      ),
      child: Scaffold(
        body: HermesMediaBubble(localMessageId: 7, onFirstPlay: onFirstPlay),
      ),
    );

    testWidgets('an unplayed inbound voice shows it, and the first play '
        'clears it and records that exact asset once', (tester) async {
      final semantics = tester.ensureSemantics();
      final played = <HermesMediaAssetVersion>[];
      final vault = _PlaybackVault();
      await tester.pumpWidget(voiceBubble(played: played, vault: vault));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey(dot)), findsOneWidget);
      expect(tester.getSize(find.byKey(const ValueKey(dot))).shortestSide, 8);
      expect(find.bySemanticsLabel('Not played yet'), findsOneWidget);
      // It marks, it does not act: no gesture, and nowhere near a tap target.
      expect(tester.getSize(find.byKey(const ValueKey(dot))).longestSide, 8);

      await tester.tap(find.byTooltip('Play'));
      await tester.pump();
      expect(find.byKey(const ValueKey(dot)), findsNothing);
      expect(find.bySemanticsLabel('Not played yet'), findsNothing);
      expect(played, [
        const HermesMediaAssetVersion(
          '22222222-2222-4222-8222-222222222222',
          1,
        ),
      ]);

      // A replay must not write a second time or bring the marker back.
      vault.finish();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Play'));
      await tester.pump();
      expect(played, hasLength(1));
      expect(find.byKey(const ValueKey(dot)), findsNothing);
      vault.finish();
      await tester.pumpAndSettle();
      semantics.dispose();
    });

    testWidgets('own outbound voice and an already played inbound one carry '
        'no marker', (tester) async {
      for (final subject in <(HermesMessageDirection, DateTime?)>[
        (HermesMessageDirection.outbound, null),
        (HermesMessageDirection.inbound, DateTime.utc(2026, 9, 18)),
      ]) {
        await tester.pumpWidget(
          voiceBubble(
            played: <HermesMediaAssetVersion>[],
            vault: _PlaybackVault(),
            direction: subject.$1,
            firstPlayedAt: subject.$2,
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byType(HermesMediaPlayback),
          findsOneWidget,
          reason: '${subject.$1} still renders its player',
        );
        expect(find.byKey(const ValueKey(dot)), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });

    testWidgets('only the played asset clears, even when the message '
        'resolves to another one first', (tester) async {
      const other = HermesMediaAssetVersion(
        '33333333-3333-4333-8333-333333333333',
        1,
      );
      final played = <HermesMediaAssetVersion>[];
      final vault = _PlaybackVault();
      // Two candidate assets on one message: the stream hands over the second
      // one, so the recorded identity must be that one and not the first.
      await tester.pumpWidget(
        createTestApp(
          overrides: _overrides(
            vault: vault,
            asset: null,
            picker: _Picker(),
            played: played,
            media: Stream.value(
              _media(
                kind: HermesMediaKind.voice,
                displayName: 'message.wav',
                version: other,
              ),
            ),
          ),
          child: const Scaffold(body: HermesMediaBubble(localMessageId: 7)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey(dot)), findsNothing);
      expect(
        find.byKey(
          const ValueKey(
            'hermes-media-unplayed-33333333-3333-4333-8333-333333333333',
          ),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byTooltip('Play'));
      await tester.pump();
      expect(played, [other]);
      vault.finish();
      await tester.pumpAndSettle();
    });

    testWidgets('it survives RTL and double text scale without adding an '
        'overflow of its own', (tester) async {
      Future<Object?> pump({required bool unplayed}) async {
        await tester.pumpWidget(
          createTestApp(
            overrides: _overrides(
              vault: _PlaybackVault(),
              asset: _media(
                kind: HermesMediaKind.voice,
                displayName: 'message.wav',
                firstPlayedAt: unplayed ? null : DateTime.utc(2026, 9, 18),
              ),
              picker: _Picker(),
              played: <HermesMediaAssetVersion>[],
            ),
            child: const Directionality(
              textDirection: TextDirection.rtl,
              child: MediaQuery(
                data: MediaQueryData(
                  size: Size(360, 640),
                  textScaler: TextScaler.linear(2),
                ),
                child: Scaffold(
                  body: SizedBox(
                    width: 360,
                    child: HermesMediaBubble(localMessageId: 7),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        return tester.takeException();
      }

      // The player's own chrome is the baseline; the marker may not make it
      // worse, and must not overflow where the baseline does not.
      final withoutMarker = await pump(unplayed: false);
      expect(find.byKey(const ValueKey(dot)), findsNothing);
      final withoutSize = tester.getSize(find.byType(AudioMessagePlaceholder));

      await tester.pumpWidget(const SizedBox.shrink());
      final withMarker = await pump(unplayed: true);
      expect(withMarker?.toString(), withoutMarker?.toString());

      final marker = find.byKey(const ValueKey(dot));
      expect(marker, findsOneWidget);
      // The marker is laid out beside the track, not on top of it: the player
      // keeps the width it had without one.
      expect(tester.getSize(find.byType(AudioMessagePlaceholder)), withoutSize);
      // Mirrored: the trailing edge is on the left, so the marker sits left of
      // the player's own centre rather than right of it.
      expect(
        tester.getCenter(marker).dx,
        lessThan(tester.getCenter(find.byType(AudioMessagePlaceholder)).dx),
      );
    });
  });

  group('goldens', () {
    setUpAll(loadDesignGoldenFonts);

    for (final brightness in Brightness.values) {
      testWidgets('${brightness.name} Hermes captioned media golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
        // Both messages are replyable so the golden shows the shipped action
        // rows: Reply/Copy/Share under the captioned one, Reply alone under
        // the bare picture.
        final entries = <HermesConversationMessage>[
          _rich(
            'Тестовое изображение — сиба-ину в японском саду 🐕',
            id: 7,
            replyable: true,
          ),
          _rich('', id: 8, replyable: true),
        ];
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: DesignGoldenFormFactor.mobile,
          // The bubble's decrypt-and-decode never completes under a disabled
          // ticker mode, so this golden opts the harness's ticker back in.
          tickerModeEnabled: true,
          overrides: _overrides(
            vault: _Vault(),
            asset: _media(),
            picker: _Picker(),
          ),
          home: Scaffold(
            body: HermesMessageHistory(
              messages: entries.map((entry) => entry.message).toList(),
              richMessages: entries,
              controller: HermesMessageHistoryController(),
              mediaEnabled: true,
              canReply: true,
              onReply: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('YESTERDAY'), findsOneWidget);
        expect(find.byType(Image), findsNWidgets(2));
        // `dart:ui` decodes on the real event loop, which a widget test only
        // runs inside `runAsync`; without this the golden rasterises the
        // reserved boxes before a single pixel of the picture exists.
        await settlePreview(tester);
        for (final image in tester.widgetList<RawImage>(
          find.byType(RawImage),
        )) {
          expect(image.image, isNotNull, reason: 'capture decoded pixels');
        }

        await expectLater(
          find.byType(HermesMessageHistory),
          matchesGoldenFile(
            'goldens/hermes_media_message_${brightness.name}.png',
          ),
        );
      });
    }
  });
}
