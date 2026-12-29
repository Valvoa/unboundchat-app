// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_unread_reader_provider.dart';
import 'package:unboundchat/features/byoc/data/model_access_evidence_provider.dart';
import 'package:unboundchat/features/byoc/domain/model_access_choice.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';

import '../../helpers/model_access_fake.dart';
import '../../unit/features/byoc/fixtures.dart' show MemoryModelStore;
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_action_target.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_pills.dart';
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart'
    show
        ConversationKind,
        HermesChannelAvailability,
        HermesMessageAuthor,
        HermesMessageDirection,
        HermesOutboxReasonCode,
        HermesOutboxState,
        HermesRecoveryState,
        MessageRole,
        MessageStatus;
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/data/providers/chat_service_providers.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/conversation_commands.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/hermes/hermes_channel_rename.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_gateway_mode_provider.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_empty_state.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/animated_message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/attachment_preview.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_player.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/image_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/message_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/citation_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_agent_badge.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_search_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_row.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/system_prompt_selector.dart';
import 'package:unboundchat/features/chat/presentation/widgets/thinking_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/tool_call_bubble.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/system_prompt_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/voice/audio_recorder_providers.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/shared/widgets/composer/media_file_card.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/hermes_send_fixture.dart';
import '../../helpers/real_icon_model.dart';
import '../../helpers/test_app.dart';

final class _PresentationMediaVault extends Mock
    implements HermesMediaVaultPort {}

final class _PresentationMediaPicker extends Mock
    implements HermesMediaPickerPort {}

const _attachmentCaptureDirectory = String.fromEnvironment(
  'HERMES_ATTACHMENT_CAPTURE_DIR',
);

final class _TestLifecycle extends Mock implements AppLifecycleService {
  bool foreground = true;
  int? openConversationId;

  @override
  void setCurrentConversation(int? conversationId) {
    openConversationId = conversationId;
  }

  @override
  bool isConversationOpen(int conversationId) {
    return foreground && openConversationId == conversationId;
  }

  @override
  int? get currentOpenConversationId => openConversationId;
}

const _captureRecoveryImages = bool.fromEnvironment(
  'HERMES_RECOVERY_REVIEW_CAPTURE',
);
const _captureOutboxReviewImages = bool.fromEnvironment(
  'HERMES_OUTBOX_REVIEW_CAPTURE',
);
const _captureArabicFontDirectory = String.fromEnvironment(
  'HERMES_ARABIC_FONT_DIR',
);
const _captureFontRequirement =
    'Hermes review capture requires HERMES_ARABIC_FONT_DIR to point to the '
    'approved directory containing NotoSansArabic-Regular.ttf and '
    'NotoSansArabic-Bold.ttf.';
const _approvedArabicFontHashes = <String, String>{
  'NotoSansArabic-Regular.ttf':
      '504d7407d86875acf7d04dfaa0fd7524d0b8797723bc4aa18022f29db25b0b6e',
  'NotoSansArabic-Bold.ttf':
      'ded6fc7359ca36d15d7aab9ef0c066e21ce48b26a069994d6602fa2cb9a1b952',
};

Future<int> _insertHermesFixtureMessage(
  AppDatabase db,
  MessagesCompanion companion,
) async {
  final localMessageId = await db.into(db.messages).insert(companion);
  final message = await (db.select(
    db.messages,
  )..where((row) => row.id.equals(localMessageId))).getSingle();
  final channel =
      await (db.select(db.hermesChannelBindings)
            ..where((row) => row.conversationId.equals(message.conversationId)))
          .getSingle();
  final isUser = message.role == MessageRole.user;
  await db
      .into(db.hermesMessageBindings)
      .insert(
        HermesMessageBindingsCompanion.insert(
          channelBindingId: channel.id,
          localMessageId: localMessageId,
          author: isUser
              ? HermesMessageAuthor.user
              : HermesMessageAuthor.assistant,
          direction: isUser
              ? HermesMessageDirection.outbound
              : HermesMessageDirection.inbound,
          relayMessageId: Value('fixture-relay-$localMessageId'),
          eventId: Value('fixture-event-$localMessageId'),
          sequence: Value(localMessageId),
          relayCreatedAtMs: Value(message.createdAt.millisecondsSinceEpoch),
        ),
      );
  return localMessageId;
}

Future<DateTime> _messageCreatedAt(AppDatabase db, int localMessageId) async =>
    (await (db.select(
      db.messages,
    )..where((row) => row.id.equals(localMessageId))).getSingle()).createdAt;

const _reviewCaptureBoundary = ValueKey('hermes-review-capture-boundary');

const _enabledButtonStates = <Set<WidgetState>>[
  {},
  {WidgetState.focused},
  {WidgetState.hovered},
  {WidgetState.pressed},
];

final class _TextButtonStyleProbe extends TextButton {
  const _TextButtonStyleProbe()
    : super(onPressed: null, child: const SizedBox.shrink());

  ButtonStyle inspectDefaultStyle(BuildContext context) =>
      super.defaultStyleOf(context);

  ButtonStyle? inspectThemeStyle(BuildContext context) =>
      super.themeStyleOf(context);
}

final class _FilledButtonStyleProbe extends FilledButton {
  const _FilledButtonStyleProbe()
    : super(onPressed: null, child: const SizedBox.shrink());

  ButtonStyle inspectDefaultStyle(BuildContext context) =>
      super.defaultStyleOf(context);

  ButtonStyle? inspectThemeStyle(BuildContext context) =>
      super.themeStyleOf(context);
}

({ButtonStyle? theme, ButtonStyle defaults}) _baseButtonStyles(
  ButtonStyleButton button,
  BuildContext context,
) {
  if (button is TextButton) {
    const probe = _TextButtonStyleProbe();
    return (
      theme: probe.inspectThemeStyle(context),
      defaults: probe.inspectDefaultStyle(context),
    );
  }
  if (button is FilledButton) {
    const probe = _FilledButtonStyleProbe();
    return (
      theme: probe.inspectThemeStyle(context),
      defaults: probe.inspectDefaultStyle(context),
    );
  }
  throw StateError('Unsupported button type: ${button.runtimeType}');
}

Color? _resolveButtonColor(
  ButtonStyleButton button,
  BuildContext context,
  Set<WidgetState> states,
  WidgetStateProperty<Color?>? Function(ButtonStyle style) property,
) {
  final widgetStyle = button.style;
  final baseStyles = _baseButtonStyles(button, context);
  final themeStyle = baseStyles.theme;
  final defaultStyle = baseStyles.defaults;
  return switch (widgetStyle == null
      ? null
      : property(widgetStyle)?.resolve(states)) {
    final color? => color,
    null => switch (themeStyle == null
        ? null
        : property(themeStyle)?.resolve(states)) {
      final color? => color,
      null => property(defaultStyle)?.resolve(states),
    },
  };
}

({Color foreground, Color background}) _resolveButtonPaint(
  ButtonStyleButton button,
  BuildContext context,
  Set<WidgetState> states, {
  required Color surface,
}) {
  final backgroundPaint =
      _resolveButtonColor(
        button,
        context,
        states,
        (style) => style.backgroundColor,
      ) ??
      Colors.transparent;
  final background = Color.alphaBlend(backgroundPaint, surface);
  final overlay =
      _resolveButtonColor(
        button,
        context,
        states,
        (style) => style.overlayColor,
      ) ??
      Colors.transparent;
  final paintedBackground = Color.alphaBlend(overlay, background);
  final foreground = _resolveButtonColor(
    button,
    context,
    states,
    (style) => style.foregroundColor,
  );
  if (foreground == null) {
    throw StateError('Enabled button has no resolved foreground color');
  }
  return (
    foreground: Color.alphaBlend(foreground, paintedBackground),
    background: paintedBackground,
  );
}

void _expectButtonContrast({
  required ButtonStyleButton button,
  required BuildContext context,
  required Color surface,
  required String description,
}) {
  final failures = <String>[];
  for (final states in _enabledButtonStates) {
    final paint = _resolveButtonPaint(
      button,
      context,
      states,
      surface: surface,
    );
    final contrast = AppChroma.contrastRatio(
      paint.foreground,
      paint.background,
    );
    if (contrast < 4.5) {
      failures.add(
        '$states $contrast ${paint.foreground.toARGB32()} '
        'on ${paint.background.toARGB32()}',
      );
    }
  }
  expect(failures, isEmpty, reason: '$description: ${failures.join('; ')}');
}

Future<void> _captureHermesReviewPng(
  WidgetTester tester,
  String fileName, {
  String directoryPath = 'build/hermes-outbox-review',
}) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_reviewCaptureBoundary),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      if (bytes == null) throw StateError('Hermes review image was empty');
      final directory = Directory(directoryPath);
      await directory.create(recursive: true);
      await File(
        '${directory.path}/$fileName',
      ).writeAsBytes(bytes.buffer.asUint8List(), flush: true);
    } finally {
      image.dispose();
    }
  });
}

Future<ByteData> _loadApprovedCaptureFont(String fileName) async {
  if (_captureArabicFontDirectory.isEmpty) {
    throw StateError(_captureFontRequirement);
  }
  final file = File.fromUri(
    Directory(_captureArabicFontDirectory).uri.resolve(fileName),
  );
  if (!await file.exists()) throw StateError(_captureFontRequirement);
  final bytes = await file.readAsBytes();
  final expectedHash = _approvedArabicFontHashes[fileName]!;
  final actualHash = sha256.convert(bytes).toString();
  if (actualHash != expectedHash) {
    throw StateError(
      'Hermes review capture font $fileName has SHA-256 $actualHash; '
      'expected $expectedHash.',
    );
  }
  return ByteData.sublistView(bytes);
}

Future<void> _loadHermesReviewArabicFonts() async {
  final loader = FontLoader('HermesReviewArabic')
    ..addFont(_loadApprovedCaptureFont('NotoSansArabic-Regular.ttf'))
    ..addFont(_loadApprovedCaptureFont('NotoSansArabic-Bold.ttf'));
  await loader.load();
}

({List<Rect> lines, Rect viewport}) _noticeLineGeometry(
  WidgetTester tester,
  String message,
) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find.descendant(of: find.text(message), matching: find.byType(RichText)),
  );
  final boxes = paragraph.getBoxesForSelection(
    TextSelection(baseOffset: 0, extentOffset: message.length),
    boxHeightStyle: ui.BoxHeightStyle.tight,
    boxWidthStyle: ui.BoxWidthStyle.tight,
  );
  expect(boxes, isNotEmpty);

  final lines = <Rect>[];
  for (final box in boxes) {
    final local = box.toRect();
    final global = Rect.fromPoints(
      paragraph.localToGlobal(local.topLeft),
      paragraph.localToGlobal(local.bottomRight),
    );
    final lineIndex = lines.indexWhere(
      (line) =>
          (line.top - global.top).abs() < 0.5 &&
          (line.bottom - global.bottom).abs() < 0.5,
    );
    if (lineIndex < 0) {
      lines.add(global);
    } else {
      lines[lineIndex] = lines[lineIndex].expandToInclude(global);
    }
  }
  lines.sort((first, second) => first.top.compareTo(second.top));

  final viewport = RenderAbstractViewport.of(paragraph);
  expect(viewport, isA<RenderBox>());
  final viewportBox = viewport as RenderBox;
  return (
    lines: lines,
    viewport: viewportBox.localToGlobal(Offset.zero) & viewportBox.size,
  );
}

bool _lineIsFullyVisible(Rect line, Rect viewport) {
  if (!line.overlaps(viewport)) return false;
  final visible = line.intersect(viewport);
  return visible.width >= line.width - 0.5 &&
      visible.height >= line.height - 0.5;
}

Future<({List<Rect> lines, Rect viewport})> _scrollNoticeLineIntoView(
  WidgetTester tester, {
  required String message,
  required bool firstLine,
  required Offset gesture,
}) async {
  var geometry = _noticeLineGeometry(tester, message);
  for (var attempt = 0; attempt < 8; attempt++) {
    final line = firstLine ? geometry.lines.first : geometry.lines.last;
    if (_lineIsFullyVisible(line, geometry.viewport)) return geometry;
    await tester.drag(
      find.byKey(const ValueKey('hermes-message-history')),
      gesture,
    );
    await tester.pumpAndSettle();
    geometry = _noticeLineGeometry(tester, message);
  }
  final line = firstLine ? geometry.lines.first : geometry.lines.last;
  expect(
    _lineIsFullyVisible(line, geometry.viewport),
    isTrue,
    reason:
        '${firstLine ? 'First' : 'Last'} notice line $line did not enter '
        'the clipped history viewport ${geometry.viewport}.',
  );
  return geometry;
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadDesignGoldenFonts();
    if (_captureRecoveryImages || _captureOutboxReviewImages) {
      await _loadHermesReviewArabicFonts();
    }
    // Composer checks start after the one-time disclosure was acknowledged.
    await initTestPreferences(
      values: {HermesSimpleModeNoticeStore.storageKey: true},
    );
  });

  Future<
    ({
      AppDatabase db,
      DriftHermesMessengerRepository repository,
      Conversation conversation,
      _TestLifecycle lifecycle,
      HermesSendFixture review,
      List<Override> overrides,
    })
  >
  createHermesHarness({
    required WidgetTester tester,
    bool transferReview = false,
    bool throwOnForbiddenRead = false,
  }) async {
    await warmRealIconModel();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final repository = DriftHermesMessengerRepository(db);
    final binding = await repository.bindChannel(
      gatewayId: 'gateway-1',
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      channelId: 'channel-1',
      displayName: 'Hermes helper',
    );
    await adoptHermesRecipient(repository, 'gateway-1');
    final review = await HermesSendFixture.create(tester);
    addTearDown(review.dispose);
    final conversation = await (db.select(
      db.conversations,
    )..where((row) => row.id.equals(binding.conversationId))).getSingle();
    final lifecycle = _TestLifecycle();
    final overrides = <Override>[
      // ChatScreen observes connectivity to clear offline send notices.
      networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ...review.overrides,
      hermesRecoveryRepositoryProvider.overrideWithValue(repository),
      databaseProvider.overrideWithValue(db),
      if (throwOnForbiddenRead) ...[
        conversationRepositoryProvider.overrideWith(
          (_) => throw StateError('Hermes read cloud conversation repository'),
        ),
      ] else
        conversationRepositoryProvider.overrideWithValue(
          ConversationRepositoryImpl(db),
        ),
      hermesMessengerRepositoryProvider.overrideWithValue(repository),
      hermesRichMessengerRepositoryProvider.overrideWithValue(repository),
      appLifecycleServiceProvider.overrideWithValue(lifecycle),
      if (throwOnForbiddenRead) ...[
        selectedModelProvider.overrideWith(
          (_) => throw StateError('Hermes read selected model'),
        ),
        filePickerServiceProvider.overrideWith(
          (_) => throw StateError('Hermes read file picker'),
        ),
        chatStreamingServiceProvider.overrideWith(
          (_) => throw StateError('Hermes read streaming service'),
        ),
        defaultSystemPromptProvider.overrideWith(
          (_) => throw StateError('Hermes read system prompt'),
        ),
        canSendMessagesProvider.overrideWith(
          (_) => throw StateError('Hermes read billing'),
        ),
        audioRecorderServiceProvider.overrideWith(
          (_) => throw StateError('Hermes read audio recorder'),
        ),
      ],
    ];
    return (
      db: db,
      repository: repository,
      conversation: conversation,
      lifecycle: lifecycle,
      review: review,
      overrides: overrides,
    );
  }

  testWidgets('saved Hermes chat wires the same recording ports as new chat', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    final picker = _PresentationMediaPicker();
    final recorder = _PresentationVoiceRecorder();
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: [
          ...harness.overrides,
          hermesMediaPickerProvider.overrideWithValue(picker),
          hermesVoiceRecorderProvider.overrideWithValue(recorder),
        ],
      ),
    );
    await tester.pumpAndSettle();
    final input = tester.widget<HermesChatInput>(find.byType(HermesChatInput));
    expect(input.mediaPicker, same(picker));
    expect(input.voiceRecorder, same(recorder));
    expect(find.byTooltip('Record voice'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('local help and error replies retain the model access warning', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    final store = MemoryModelStore();
    store.choices['gateway-1'] =
        const ModelAccessChoice(
          kind: ModelAccessKind.openRouterKey,
          provider: 'openrouter',
          requestId: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          defaultRequestId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        ).complete(
          state: ModelAccessState.savedUnverified,
          reason: 'no_credit',
          at: DateTime.utc(2020),
        );
    final fake = FakeModelCredentials()
      ..verificationState = AgentVerificationState.noCredit;
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: [
          ...harness.overrides,
          modelAccessEvidenceStoreProvider.overrideWithValue(store),
          agentCredentialsClientProvider(
            'gateway-1',
          ).overrideWithValue(fake.client),
        ],
      ),
    );
    await tester.pumpAndSettle();
    for (final (text, status) in [
      ('Local commands: /help /model', MessageStatus.sent),
      ('Provider error: credit exhausted', MessageStatus.sent),
      ('Partial streaming preview', MessageStatus.streaming),
    ]) {
      await _insertHermesFixtureMessage(
        harness.db,
        MessagesCompanion.insert(
          conversationId: harness.conversation.id,
          content: text,
          role: MessageRole.assistant,
          status: status,
          createdAt: Value(DateTime.now().toUtc().add(const Duration(days: 1))),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('agent-model-warning')), findsOneWidget);
      expect(store.choices['gateway-1']!.verificationReason, 'no_credit');
    }
    expect(
      fake.calls.where((c) => c.body['command'] == 'verify'),
      hasLength(1),
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  for (final dark in [false, true]) {
    testWidgets(
      'attachment-only Hermes surface ${dark ? 'dark' : 'light'} keeps media and delivery controls',
      (tester) async {
        tester.view.physicalSize = const Size(412, 892);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final harness = await createHermesHarness(tester: tester);
        addTearDown(harness.db.close);
        final id = await _insertHermesFixtureMessage(
          harness.db,
          MessagesCompanion.insert(
            conversationId: harness.conversation.id,
            content: '',
            role: MessageRole.user,
            createdAt: Value(DateTime(2026, 9, 14, 9, 30)),
            status: MessageStatus.sent,
          ),
        );
        final message = await (harness.db.select(
          harness.db.messages,
        )..where((row) => row.id.equals(id))).getSingle();
        final vault = _PresentationMediaVault(),
            picker = _PresentationMediaPicker();
        when(() => picker.canSave).thenReturn(true);
        when(() => picker.canShare).thenReturn(true);
        const asset = HermesStoredMedia(
          version: HermesMediaAssetVersion(
            '11111111-1111-4111-8111-111111111111',
            1,
          ),
          direction: HermesMessageDirection.outbound,
          kind: HermesMediaKind.document,
          mimeType: 'text/plain',
          displayName: 'Synthetic attachment.txt',
          state: HermesMediaAssetState.ready,
          size: 58,
          sha256: null,
          ciphertextSize: null,
          ciphertextSha256: null,
        );
        for (final kind in ['file', 'caption', 'reply', 'prompt']) {
          var canceled = 0;
          final shown = message.copyWith(
            content: kind == 'caption' ? '[Files attached]' : '',
            role: kind == 'prompt' ? MessageRole.assistant : MessageRole.user,
          );
          final rich = HermesConversationMessage(
            message: shown,
            textFormat: HermesTextFormat.plain,
            reply: kind == 'reply'
                ? HermesReplyReference(
                    relayMessageId: 'synthetic-parent',
                    targetMessage: message.copyWith(
                      id: id + 1,
                      content: 'Saved reply target',
                    ),
                  )
                : null,
            prompt: kind == 'prompt'
                ? HermesPrompt(
                    body: 'Synthetic approval prompt',
                    promptId: 'aaaaaa.bbbbbbbb',
                    kind: HermesPromptKind.approval,
                    options: const [
                      HermesPromptOption(id: 'approve', label: 'Approve'),
                    ],
                    state: HermesPromptState.open,
                    ownerEvidence: HermesPromptOwnerEvidence.matching,
                    selectedOptionId: null,
                  )
                : null,
            reactions: const [],
            relayBinding: null,
          );
          await tester.pumpWidget(
            RepaintBoundary(
              key: _reviewCaptureBoundary,
              child: createTestApp(
                theme: dark ? AppTheme.dark : AppTheme.light,
                overrides: [
                  ...harness.overrides,
                  hermesMediaVaultProvider.overrideWithValue(vault),
                  hermesMediaPickerProvider.overrideWithValue(picker),
                  hermesMessageMediaProvider.overrideWith(
                    (ref, messageId) => Stream.value(asset),
                  ),
                ],
                child: Scaffold(
                  body: AppCanvas(
                    child: HermesMessageHistory(
                      key: ValueKey(kind),
                      messages: [shown],
                      richMessages: [rich],
                      controller: HermesMessageHistoryController(),
                      mediaEnabled: true,
                      deliveryByMessageId: {
                        id: HermesMessageDelivery(
                          localMessageId: id,
                          status: HermesMessageDeliveryStatus.needsReview,
                          canRetry: false,
                          canCancel: true,
                        ),
                      },
                      onCancel: (messageId) {
                        expect(messageId, id);
                        canceled++;
                      },
                      onSendAgain: (_) {},
                      onOpenReplyTarget: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('Synthetic attachment.txt'), findsOneWidget);
          // The file's own actions now live in the card's menu, not in a
          // loose row of text buttons under it.
          expect(find.byType(MediaFileCard), findsOneWidget);
          expect(
            find.widgetWithText(TextButton, 'Save to device'),
            findsNothing,
          );
          final clock = MaterialLocalizations.of(
            tester.element(find.byType(HermesMessageHistory)),
          ).formatTimeOfDay(const TimeOfDay(hour: 9, minute: 30));
          expect(find.text(clock), findsOneWidget);
          if (_attachmentCaptureDirectory.isNotEmpty) {
            await _captureHermesReviewPng(
              tester,
              '${dark ? 'dark' : 'light'}-$kind.png',
              directoryPath: _attachmentCaptureDirectory,
            );
          }
          final gradients = find.descendant(
            of: find.byType(HermesMessageHistory),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Container &&
                  widget.decoration is BoxDecoration &&
                  (widget.decoration! as BoxDecoration).gradient != null,
            ),
          );
          expect(
            gradients,
            kind == 'caption' || kind == 'reply'
                ? findsOneWidget
                : findsNothing,
          );
          if (kind != 'prompt') {
            expect(find.text('Needs review'), findsOneWidget);
            expect(find.text('Send again'), findsOneWidget);
            await tester.tap(find.text("Don't send"));
            expect(canceled, 1);
          }
          if (kind == 'caption') {
            expect(find.text('[Files attached]'), findsOneWidget);
          }
          if (kind == 'reply') {
            expect(find.text('Saved reply target'), findsOneWidget);
          }
          if (kind == 'prompt') {
            expect(find.text('Synthetic approval prompt'), findsOneWidget);
          }
          expect(tester.takeException(), isNull);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets(
    'real Hermes binding sends without a model or forbidden provider reads',
    (tester) async {
      final harness = await createHermesHarness(
        tester: tester,
        transferReview: true,
        throwOnForbiddenRead: true,
      );
      addTearDown(harness.db.close);
      await _insertHermesFixtureMessage(
        harness.db,
        MessagesCompanion.insert(
          conversationId: harness.conversation.id,
          content: 'hidden tool content',
          role: MessageRole.tool,
          status: MessageStatus.sent,
        ),
      );
      await _insertHermesFixtureMessage(
        harness.db,
        MessagesCompanion.insert(
          conversationId: harness.conversation.id,
          content: 'plain visible reply',
          role: MessageRole.assistant,
          status: MessageStatus.sent,
          modelId: const Value('poisoned-model'),
          thinkingContent: const Value('hidden thinking'),
          toolCalls: const Value('[{"id":"hidden-tool"}]'),
        ),
      );
      final deletedMessageId = await _insertHermesFixtureMessage(
        harness.db,
        MessagesCompanion.insert(
          conversationId: harness.conversation.id,
          content: 'hidden deleted content',
          role: MessageRole.user,
          status: MessageStatus.sent,
        ),
      );
      await (harness.db.update(harness.db.messages)
            ..where((row) => row.id.equals(deletedMessageId)))
          .write(const MessagesCompanion(isDeleted: Value(true)));

      await tester.pumpWidget(
        createTestApp(
          child: ChatScreen(conversationId: harness.conversation.id),
          overrides: harness.overrides,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(HermesChatInput), findsOneWidget);
      expect(find.byType(ChatInput), findsNothing);
      expect(find.byType(ChatAppBar), findsNothing);
      expect(find.byType(ChatEmptyState), findsNothing);
      expect(find.byType(ChatMessageList), findsNothing);
      // Desktop drops now belong to the Hermes composer; ordinary attachment
      // and model providers remain forbidden below.
      expect(
        find.descendant(
          of: find.byType(HermesChatDropTarget),
          matching: find.byType(DropTarget),
        ),
        findsOneWidget,
      );
      expect(find.byType(AnimatedMessageBubble), findsNothing);
      expect(find.byType(MessageBubble), findsNothing);
      expect(find.byType(MessageActions), findsNothing);
      expect(find.byType(AttachmentPreview), findsNothing);
      expect(find.byType(AudioMessagePlayer), findsNothing);
      expect(find.byType(GeneratedImageBubble), findsNothing);
      expect(find.byType(CitationSection), findsNothing);
      expect(find.byType(SystemPromptSelector), findsNothing);
      expect(find.byType(ThinkingSection), findsNothing);
      expect(find.byType(ToolCallBubble), findsNothing);
      expect(find.text('hidden tool content'), findsNothing);
      expect(find.text('hidden thinking'), findsNothing);
      expect(find.text('hidden deleted content'), findsNothing);
      expect(find.text('plain visible reply'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
      await tester.pumpAndSettle();
      final searchBar = tester.widget<ConversationSearchBar>(
        find.byType(ConversationSearchBar),
      );
      expect(searchBar.messageContents, ['plain visible reply']);

      await tester.enterText(
        find.byKey(const ValueKey('hermes-text-field')),
        'plain Hermes text',
      );
      await tester.pump();
      final originalParent = ModalRoute.of(
        tester.element(find.byKey(const ValueKey('hermes-text-field'))),
      )!;
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await settleHermesSend(tester);
      expect(originalParent.isActive, isTrue);
      expect(originalParent.isCurrent, isTrue);
      await settleHermesSend(tester);
      await tester.pumpAndSettle();

      final outbox = await harness.db
          .select(harness.db.hermesOutboxItems)
          .get();
      expect(outbox, hasLength(1));
      final messages =
          await (harness.db.select(harness.db.messages)..where(
                (row) => row.conversationId.equals(harness.conversation.id),
              ))
              .get();
      expect(messages.last.content, 'plain Hermes text');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'production Hermes screen shows saved rich reply and reaction actions',
    (tester) async {
      final harness = await createHermesHarness(tester: tester);
      addTearDown(harness.db.close);
      await harness.repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'channel-1',
            eventId: 'rich-screen-event',
            relayMessageId: 'rich-screen-message',
            sequence: 1,
            direction: HermesMessageDirection.inbound,
            text: '**Saved rich text**',
            createdAt: DateTime.utc(2026, 1, 2),
            metadata: const HermesRichEventMetadata(
              version: 2,
              textFormat: HermesTextFormat.markdown,
              reactions: HermesMetadataField.present([
                HermesReaction(actor: HermesReactionActor.hermes, emoji: '✅'),
              ]),
            ),
          ),
        ],
      );

      await tester.pumpWidget(
        createTestApp(
          child: ChatScreen(conversationId: harness.conversation.id),
          overrides: harness.overrides,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Reply'), findsOneWidget);
      expect(find.text('✅'), findsOneWidget);
      expect(find.byType(SelectionArea), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('mounted Hermes screen explains saved gaps and recovery blocks', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    var recovery = await harness.repository.adoptRecipient(
      const HermesRecipientAdoption(
        gatewayId: 'gateway-1',
        registeredRecipientId: '11111111-1111-4111-8111-111111111111',
        registeredDeviceGeneration: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
        protocol: HermesRecipientProtocol.version2,
        expectedStoredEpoch: HermesStoredRecipientEpoch(
          recipientId: '11111111-1111-4111-8111-111111111111',
          deviceGeneration: hermesSendDeviceGeneration,
        ),
      ),
    );

    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();

    await harness.repository.bindChannel(
      gatewayId: 'gateway-2',
      localDeviceId: '22222222-2222-4222-8222-222222222222',
      channelId: 'channel-2',
      displayName: 'Other helper',
    );
    final unrelatedGateway =
        (await harness.db.select(harness.db.hermesGatewayAccounts).get())
            .singleWhere((row) => row.gatewayId == 'gateway-2');
    await harness.db
        .into(harness.db.hermesHistoryGaps)
        .insert(
          HermesHistoryGapsCompanion.insert(
            gatewayAccountId: unrelatedGateway.id,
            recipientId: '22222222-2222-4222-8222-222222222222',
            deviceGeneration: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
            fromExclusive: 0,
            throughCursor: 2,
          ),
        );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('hermes-recovery-notice')), findsNothing);

    recovery = await harness.repository.persistNormalGap(
      HermesRecoveryGapPage(
        fence: recovery.fence,
        fromExclusive: 0,
        throughCursor: 4,
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Some earlier activity from this agent may be missing. '
        'Messages saved on this device are still here.',
      ),
      findsOneWidget,
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('hermes-text-field')))
          .enabled,
      isTrue,
    );

    recovery = await harness.repository.blockRecovery(
      recovery.fence,
      state: HermesRecoveryState.cursorAhead,
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        'This agent\u2019s connection needs recovery. '
        'Your saved messages are still here.',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('Some earlier activity from this agent'),
      findsNothing,
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('hermes-text-field')))
          .enabled,
      isFalse,
    );

    recovery = await harness.repository.adoptRecipient(
      const HermesRecipientAdoption(
        gatewayId: 'gateway-1',
        registeredRecipientId: '33333333-3333-4333-8333-333333333333',
        registeredDeviceGeneration: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
        protocol: HermesRecipientProtocol.version2,
        expectedStoredEpoch: HermesStoredRecipientEpoch(
          recipientId: '11111111-1111-4111-8111-111111111111',
          deviceGeneration: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Some earlier activity from this agent'),
      findsOneWidget,
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('hermes-text-field')))
          .enabled,
      isTrue,
    );
    expect(recovery.historyGaps, hasLength(1));

    await harness.repository.quarantineRestoredCandidate();
    await tester.pumpAndSettle();
    expect(
      find.textContaining('This agent\u2019s connection needs recovery'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Some earlier activity from this agent'),
      findsNothing,
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('hermes-text-field')))
          .enabled,
      isFalse,
    );

    await harness.repository.adoptRecipient(
      const HermesRecipientAdoption(
        gatewayId: 'gateway-1',
        registeredRecipientId: '33333333-3333-4333-8333-333333333333',
        registeredDeviceGeneration: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
        protocol: HermesRecipientProtocol.version2,
        expectedStoredEpoch: HermesStoredRecipientEpoch(
          recipientId: '33333333-3333-4333-8333-333333333333',
          deviceGeneration: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Some earlier activity from this agent'),
      findsOneWidget,
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('hermes-text-field')))
          .enabled,
      isTrue,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('Hermes recovery notice AppCanvas matrix stays usable', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    var recovery = await harness.repository.adoptRecipient(
      const HermesRecipientAdoption(
        gatewayId: 'gateway-1',
        registeredRecipientId: '11111111-1111-4111-8111-111111111111',
        registeredDeviceGeneration: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
        protocol: HermesRecipientProtocol.version2,
        expectedStoredEpoch: HermesStoredRecipientEpoch(
          recipientId: '11111111-1111-4111-8111-111111111111',
          deviceGeneration: hermesSendDeviceGeneration,
        ),
      ),
    );
    final review = await harness.repository.queueText(
      conversationId: harness.conversation.id,
      text: 'Old delivery that must stay reachable for review.',
    );
    final startedAt = DateTime.utc(2027, 1, 2);
    for (var index = 0; index < 30; index++) {
      await _insertHermesFixtureMessage(
        harness.db,
        MessagesCompanion.insert(
          conversationId: harness.conversation.id,
          content:
              'Representative recovery message $index with readable '
              'long text ${index == 29 ? 'and a searchable needle ' : ''}'
              '${List.filled(10, 'padding ').join()}',
          role: index.isEven ? MessageRole.user : MessageRole.assistant,
          status: MessageStatus.sent,
          createdAt: Value(startedAt.add(Duration(minutes: index))),
        ),
      );
    }
    recovery = await harness.repository.persistNormalGap(
      HermesRecoveryGapPage(
        fence: recovery.fence,
        fromExclusive: 0,
        throughCursor: 4,
      ),
    );

    Widget recoveryApp({
      required ThemeData theme,
      required Locale locale,
      required double textScale,
      required bool reducedMotion,
      required bool desktop,
      double keyboardInset = 0,
    }) {
      final effectiveTheme = locale.languageCode == 'ar'
          ? theme.copyWith(
              textTheme: theme.textTheme.apply(
                fontFamilyFallback: const ['HermesReviewArabic'],
              ),
              primaryTextTheme: theme.primaryTextTheme.apply(
                fontFamilyFallback: const ['HermesReviewArabic'],
              ),
            )
          : theme;
      return RepaintBoundary(
        key: _reviewCaptureBoundary,
        child: createTestApp(
          locale: locale,
          theme: effectiveTheme,
          overrides: harness.overrides,
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(textScale),
                disableAnimations: reducedMotion,
                accessibleNavigation: reducedMotion,
                viewInsets: EdgeInsets.only(bottom: keyboardInset),
              ),
              child: AppCanvas(
                child: desktop
                    ? Scaffold(
                        body: ChatScreen(
                          conversationId: harness.conversation.id,
                          desktopEmbedded: true,
                        ),
                      )
                    : ChatScreen(conversationId: harness.conversation.id),
              ),
            ),
          ),
        ),
      );
    }

    for (final preset in AccentPresets.all) {
      for (final brightness in const [Brightness.light, Brightness.dark]) {
        final desktop = brightness == Brightness.dark;
        tester.view.physicalSize = desktop
            ? const Size(1280, 800)
            : const Size(412, 892);
        await tester.pumpWidget(
          recoveryApp(
            theme: AppTheme.fromSeed(preset.color, brightness),
            locale: const Locale('en'),
            textScale: 1,
            reducedMotion: brightness == Brightness.dark,
            desktop: desktop,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          tester.takeException(),
          isNull,
          reason: '${preset.name} $brightness',
        );
        expect(find.byType(AppCanvas), findsOneWidget);
        expect(find.byType(SelectionArea), findsOneWidget);
        final gapNotice = find.textContaining(
          'Some earlier activity from this agent',
        );
        expect(gapNotice, findsNothing);
        final history = tester.widget<HermesMessageHistory>(
          find.byType(HermesMessageHistory),
        );
        history.controller.scrollToMessage(
          messageIndex: 0,
          messageCount: history.richMessages?.length ?? history.messages.length,
          duration: Duration.zero,
        );
        await tester.pumpAndSettle();
        expect(gapNotice, findsOneWidget);
        expect(
          tester
              .widget<TextField>(
                find.byKey(const ValueKey('hermes-text-field')),
              )
              .enabled,
          isTrue,
        );
        for (final key in const [
          ValueKey('hermes-search-button'),
          ValueKey('hermes-send-button'),
        ]) {
          final size = tester.getSize(find.byKey(key));
          expect(size.width, greaterThanOrEqualTo(44));
          expect(size.height, greaterThanOrEqualTo(44));
        }
        if (_captureRecoveryImages &&
            preset == AccentPresets.all.first &&
            brightness == Brightness.light) {
          await _captureHermesReviewPng(
            tester,
            'light-mobile-gap.png',
            directoryPath: 'build/hermes-recovery-review',
          );
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      }
    }

    final outbox = await harness.db
        .select(harness.db.hermesOutboxItems)
        .getSingle();
    await (harness.db.update(
      harness.db.hermesOutboxItems,
    )..where((table) => table.id.equals(outbox.id))).write(
      HermesOutboxItemsCompanion(
        state: const Value(HermesOutboxState.needsReview),
        firstAttemptAt: Value(DateTime.utc(2026, 1, 1)),
        reasonCode: const Value(HermesOutboxReasonCode.retryWindowExpired),
      ),
    );
    recovery = await harness.repository.blockRecovery(
      recovery.fence,
      state: HermesRecoveryState.missingAckProof,
    );
    expect(recovery.historyGaps, hasLength(1));

    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpWidget(
      recoveryApp(
        theme: AppTheme.fromSeed(AccentPresets.all.last.color, Brightness.dark),
        locale: const Locale('en'),
        textScale: 1,
        reducedMotion: true,
        desktop: true,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
    await tester.pumpAndSettle();
    final searchBar = find.byType(ConversationSearchBar);
    final searchField = find.descendant(
      of: searchBar,
      matching: find.byType(TextField),
    );
    await tester.enterText(searchField, 'needle');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(searchBar, findsOneWidget);
    expect(find.textContaining('searchable needle'), findsOneWidget);
    expect(
      find.textContaining('This agent\u2019s connection needs recovery'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Some earlier activity from this agent'),
      findsNothing,
    );
    final searchTarget = tester
        .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
        .searchNavigationTarget;
    if (_captureRecoveryImages) {
      await _captureHermesReviewPng(
        tester,
        'dark-desktop-blocked-with-history.png',
        directoryPath: 'build/hermes-recovery-review',
      );
    }
    await tester.tap(find.byKey(const ValueKey('hermes-review-button')));
    await tester.pumpAndSettle();
    expect(searchBar, findsOneWidget);
    expect(
      tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .searchNavigationTarget,
      same(searchTarget),
    );
    expect(
      find.byKey(ValueKey('hermes-delivery-${review.localMessageId}')),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));

    tester.view.physicalSize = const Size(412, 892);
    await tester.pumpWidget(
      recoveryApp(
        theme: AppTheme.fromSeed(AccentPresets.all[5].color, Brightness.light),
        locale: const Locale('ar'),
        textScale: 2,
        reducedMotion: true,
        desktop: false,
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(HermesChatInput)),
    )!;
    expect(find.text(l10n.hermesRecoveryBlockedNotice), findsOneWidget);
    expect(
      Directionality.of(tester.element(find.byType(HermesChatInput))),
      TextDirection.rtl,
    );
    expect(
      MediaQuery.of(
        tester.element(find.byType(HermesChatInput)),
      ).disableAnimations,
      isTrue,
    );
    final semanticsHandle = tester.ensureSemantics();
    expect(
      tester
          .getSemantics(find.byKey(const ValueKey('hermes-recovery-notice')))
          .label,
      l10n.hermesRecoveryBlockedNotice,
    );
    semanticsHandle.dispose();
    expect(tester.takeException(), isNull);
    if (_captureRecoveryImages) {
      await _captureHermesReviewPng(
        tester,
        'arabic-2x-mobile-block.png',
        directoryPath: 'build/hermes-recovery-review',
      );
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));

    tester.view.physicalSize = const Size(412, 640);
    await tester.pumpWidget(
      recoveryApp(
        theme: AppTheme.fromSeed(
          AccentPresets.all.first.color,
          Brightness.dark,
        ),
        locale: const Locale('ar'),
        textScale: 2,
        reducedMotion: true,
        desktop: false,
        keyboardInset: 220,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(HermesMessageHistory), findsOneWidget);
    expect(find.byType(HermesChatInput), findsOneWidget);
    final shortL10n = AppLocalizations.of(
      tester.element(find.byType(HermesChatInput)),
    )!;
    final noticeMessage = shortL10n.hermesRecoveryBlockedNotice;
    expect(find.text(noticeMessage), findsOneWidget);
    expect(
      Directionality.of(tester.element(find.byType(HermesChatInput))),
      TextDirection.rtl,
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('hermes-text-field')))
          .enabled,
      isFalse,
    );
    for (final key in const [
      ValueKey('hermes-search-button'),
      ValueKey('hermes-review-button'),
      ValueKey('hermes-text-field'),
      ValueKey('hermes-send-button'),
    ]) {
      final size = tester.getSize(find.byKey(key));
      expect(size.width, greaterThanOrEqualTo(44), reason: key.toString());
      expect(size.height, greaterThanOrEqualTo(44), reason: key.toString());
    }

    final initialGeometry = _noticeLineGeometry(tester, noticeMessage);
    expect(
      initialGeometry.lines.length,
      greaterThan(1),
      reason: initialGeometry.lines.toString(),
    );
    final firstLineGeometry = await _scrollNoticeLineIntoView(
      tester,
      message: noticeMessage,
      firstLine: true,
      gesture: const Offset(0, 96),
    );
    expect(
      _lineIsFullyVisible(
        firstLineGeometry.lines.first,
        firstLineGeometry.viewport,
      ),
      isTrue,
    );
    expect(
      firstLineGeometry.lines.first.top,
      greaterThan(initialGeometry.lines.first.top),
    );
    expect(tester.takeException(), isNull);
    if (_captureRecoveryImages) {
      await _captureHermesReviewPng(
        tester,
        'arabic-2x-short-first-line.png',
        directoryPath: 'build/hermes-recovery-review',
      );
    }

    final lastLineGeometry = await _scrollNoticeLineIntoView(
      tester,
      message: noticeMessage,
      firstLine: false,
      gesture: const Offset(0, -96),
    );
    expect(
      _lineIsFullyVisible(
        lastLineGeometry.lines.last,
        lastLineGeometry.viewport,
      ),
      isTrue,
    );
    expect(
      lastLineGeometry.lines.last.bottom,
      lessThan(firstLineGeometry.lines.last.bottom),
    );
    expect(tester.takeException(), isNull);
    if (_captureRecoveryImages) {
      await _captureHermesReviewPng(
        tester,
        'arabic-2x-short-last-line.png',
        directoryPath: 'build/hermes-recovery-review',
      );
      await _captureHermesReviewPng(
        tester,
        'short-keyboard-block.png',
        directoryPath: 'build/hermes-recovery-review',
      );
    }

    await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
    await tester.pumpAndSettle();
    expect(find.byType(ConversationSearchBar), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
    await tester.pumpAndSettle();
    expect(find.byType(ConversationSearchBar), findsNothing);

    await tester.tap(find.byKey(const ValueKey('hermes-review-button')));
    await tester.pumpAndSettle();
    final cancel = find.byKey(
      ValueKey('hermes-cancel-${review.localMessageId}'),
    );
    expect(cancel, findsOneWidget);
    final cancelSize = tester.getSize(cancel);
    expect(cancelSize.width, greaterThanOrEqualTo(44));
    expect(cancelSize.height, greaterThanOrEqualTo(44));
    expect(cancel.hitTestable(), findsOneWidget);
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(find.text(shortL10n.hermesDeliveryStoppedRetrying), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('stale web toggle resets before send', (tester) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HermesChatInput)),
    );
    container.read(webSearchEnabledProvider.notifier).state = true;

    await tester.enterText(
      find.byKey(const ValueKey('hermes-text-field')),
      'agent reset',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await tester.pumpAndSettle();

    expect(container.read(webSearchEnabledProvider), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('mounted delivery actions cancel and safely retry the same ID', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    final queued = await harness.repository.queueText(
      conversationId: harness.conversation.id,
      text: 'keep this exact message identity',
    );
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Queued'), findsOneWidget);
    await tester.tap(
      find.byKey(ValueKey('hermes-cancel-${queued.localMessageId}')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Canceled'), findsOneWidget);

    await tester.tap(
      find.byKey(ValueKey('hermes-retry-${queued.localMessageId}')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Queued'), findsOneWidget);
    final rows = await harness.db.select(harness.db.hermesOutboxItems).get();
    expect(rows, hasLength(1));
    final binding = await (harness.db.select(
      harness.db.hermesMessageBindings,
    )..where((row) => row.id.equals(rows.single.messageBindingId))).getSingle();
    expect(binding.localMessageId, queued.localMessageId);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'tapping Retry on an old Not sent message shows the review with Don\'t send and Send again',
    (tester) async {
      final harness = await createHermesHarness(tester: tester);
      addTearDown(harness.db.close);
      final queued = await harness.repository.queueText(
        conversationId: harness.conversation.id,
        text: 'an old rejected message',
      );
      final old = DateTime.now().subtract(const Duration(days: 29));
      await harness.db
          .update(harness.db.hermesOutboxItems)
          .write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.failed),
              reasonCode: const Value(HermesOutboxReasonCode.remoteRejected),
              firstAttemptAt: Value(old),
              lastAttemptAt: Value(old),
            ),
          );
      await tester.pumpWidget(
        createTestApp(
          child: ChatScreen(conversationId: harness.conversation.id),
          overrides: harness.overrides,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Not sent'), findsOneWidget);
      final retry = find.byKey(
        ValueKey('hermes-retry-${queued.localMessageId}'),
      );
      expect(retry.hitTestable(), findsOneWidget);
      await tester.tap(retry);
      await tester.pumpAndSettle();

      expect(retry, findsNothing);
      expect(
        find.descendant(
          of: find.byKey(ValueKey('hermes-cancel-${queued.localMessageId}')),
          matching: find.text("Don't send"),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(ValueKey('hermes-send-again-${queued.localMessageId}')),
        findsOneWidget,
      );
      final row = await harness.db
          .select(harness.db.hermesOutboxItems)
          .getSingle();
      expect(row.state, HermesOutboxState.needsReview);
      expect(row.reasonCode, HermesOutboxReasonCode.retryWindowExpired);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('send again reports a failed current-owner action', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final harness = await createHermesHarness(
      tester: tester,
      transferReview: true,
    );
    addTearDown(harness.db.close);
    final queued = await harness.repository.queueText(
      conversationId: harness.conversation.id,
      text: 'PRIVATE_FAILURE_SENTINEL',
    );
    await harness.db
        .update(harness.db.hermesOutboxItems)
        .write(
          const HermesOutboxItemsCompanion(
            state: Value(HermesOutboxState.needsReview),
          ),
        );
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hermes-review-button')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey('hermes-send-again-${queued.localMessageId}')),
    );
    await tester.pumpAndSettle();
    await harness.db
        .update(harness.db.hermesOutboxItems)
        .write(
          const HermesOutboxItemsCompanion(
            state: Value(HermesOutboxState.failed),
          ),
        );
    await tester.tap(find.byKey(const ValueKey('hermes-confirm-send-again')));
    await settleHermesSend(tester);
    await tester.pumpAndSettle();
    expect(
      logs.join(),
      contains(
        'ui.hermes_outbox_resend_decision.observed localMessageId=lt100 reason=failed',
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE_FAILURE_SENTINEL')));
    expect(
      await harness.db.select(harness.db.hermesOutboxItems).get(),
      hasLength(1),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('plural review banner is a live region and stacks at scale two', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(2)),
            child: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: HermesChatInput(
                  onSend: (_) async {},
                  deliveryDiagnostics: const HermesConversationDelivery(
                    availability: HermesConversationAvailability.available,
                    messages: {},
                    blockedReviewMessageId: 18,
                    needsReviewCount: 2,
                    blockedReviewOutboxId: 97,
                    claimHeadOutboxId: 97,
                    claimHeadMessageDeleted: false,
                  ),
                  onReview: (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final text = find.text(
      '2 older messages need review before this chat can send more.',
    );
    final review = find.byKey(const ValueKey('hermes-review-button'));
    expect(
      tester.getTopLeft(review).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(text).dy),
    );
    final liveRegion = find.ancestor(
      of: text,
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is Semantics && (widget.properties.liveRegion ?? false),
      ),
    );
    expect(liveRegion, findsOneWidget);
    expect(
      tester.getSemantics(liveRegion).flagsCollection.isLiveRegion,
      isTrue,
    );
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('review banner reaches old message and confirms a fresh ID', (
    tester,
  ) async {
    final diagnosticLogs = <String>[];
    AppLogger.instance.installSessionSink(diagnosticLogs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final harness = await createHermesHarness(
      tester: tester,
      transferReview: true,
    );
    addTearDown(harness.db.close);
    final old = await harness.repository.queueText(
      conversationId: harness.conversation.id,
      text: 'old work that may already be running',
    );
    final oldRow = await harness.db
        .select(harness.db.hermesOutboxItems)
        .getSingle();
    await (harness.db.update(
      harness.db.hermesOutboxItems,
    )..where((row) => row.id.equals(oldRow.id))).write(
      HermesOutboxItemsCompanion(
        state: const Value(HermesOutboxState.needsReview),
        firstAttemptAt: Value(DateTime.utc(2026, 1, 1)),
        reasonCode: const Value(HermesOutboxReasonCode.retryWindowExpired),
      ),
    );
    await harness.repository.queueText(
      conversationId: harness.conversation.id,
      text: 'PRIVATE_SECOND_REVIEW_SENTINEL',
    );
    final secondRow =
        (await harness.db.select(harness.db.hermesOutboxItems).get()).last;
    await (harness.db.update(
      harness.db.hermesOutboxItems,
    )..where((row) => row.id.equals(secondRow.id))).write(
      const HermesOutboxItemsCompanion(
        state: Value(HermesOutboxState.needsReview),
      ),
    );
    // Explicitly newer than the blocked message. The transcript now orders by
    // the relay clock, so "newer" has to be a real timestamp rather than an
    // insertion order that happens to land in the same second.
    final blockedAt = await _messageCreatedAt(harness.db, old.localMessageId);
    for (var index = 0; index < 35; index++) {
      await _insertHermesFixtureMessage(
        harness.db,
        MessagesCompanion.insert(
          conversationId: harness.conversation.id,
          content:
              'newer transcript entry $index '
              '${List.filled(18, 'padding ').join()}',
          role: MessageRole.assistant,
          status: MessageStatus.sent,
          createdAt: Value(blockedAt.add(Duration(minutes: index + 1))),
        ),
      );
    }

    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Needs review'), findsNothing);
    expect(
      find.text('2 older messages need review before this chat can send more.'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('hermes-review-blocked-message')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('hermes-review-button')));
    await tester.pumpAndSettle();
    expect(find.text('Needs review'), findsNWidgets(2));
    await tester.tap(
      find.byKey(ValueKey('hermes-send-again-${old.localMessageId}')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Send again?'), findsOneWidget);
    expect(
      find.text(
        'Hermes may already have received this message. Sending it again could repeat the work.',
      ),
      findsOneWidget,
    );

    final warning = diagnosticLogs.singleWhere(
      (line) => line.contains('event=ui.hermes_outbox_warning.observed'),
    );
    expect(warning, contains('count=2'));
    expect(warning, contains('claimHeadOutboxId=lt100'));
    expect(warning, contains('claimHeadMessageDeleted=false'));
    final review = diagnosticLogs.singleWhere(
      (line) => line.contains('event=ui.hermes_outbox_review.observed'),
    );
    for (final event in [warning, review]) {
      expect(event, contains(' outboxId=lt100 '));
      expect(event, contains(' localMessageId=lt100'));
      expect(
        event,
        isNot(
          matches(
            RegExp(r' (outboxId|localMessageId|claimHeadOutboxId)=\d+\b'),
          ),
        ),
      );
    }
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(TextButton, 'Cancel'),
      ),
    );
    await tester.pumpAndSettle();
    expect(diagnosticLogs.join(), contains('reason=dismissed'));
    expect(find.text('Needs review'), findsNWidgets(2));
    expect(
      find.text('2 older messages need review before this chat can send more.'),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(ValueKey('hermes-send-again-${old.localMessageId}')),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      find.text('2 older messages need review before this chat can send more.'),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(ValueKey('hermes-send-again-${old.localMessageId}')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hermes-confirm-send-again')));
    await settleHermesSend(tester);
    await tester.pumpAndSettle();
    final outboxRows = await harness.db
        .select(harness.db.hermesOutboxItems)
        .get();
    expect(diagnosticLogs.join(), contains('reason=confirmed'));
    expect(
      find.text(
        'An older message needs review before this chat can send more.',
      ),
      findsOneWidget,
    );
    expect(
      diagnosticLogs.join(),
      contains(
        'ui.hermes_outbox_resend_decision.observed localMessageId=lt100 reason=ok',
      ),
    );
    expect(outboxRows, hasLength(3));
    expect(outboxRows[1].state, HermesOutboxState.needsReview);
    expect(
      diagnosticLogs.join(),
      contains('ui.hermes_outbox_warning.observed count=1 outboxId=lt100'),
    );
    expect(
      diagnosticLogs.join(),
      isNot(contains('PRIVATE_SECOND_REVIEW_SENTINEL')),
    );
    final bindings = await harness.db
        .select(harness.db.hermesMessageBindings)
        .get();
    final newBinding = bindings.singleWhere(
      (binding) => binding.id == outboxRows.last.messageBindingId,
    );
    expect(newBinding.localMessageId, isNot(old.localMessageId));
    expect(newBinding.clientMessageId, isNot(old.clientMessageId));
    expect(outboxRows.first.state, HermesOutboxState.cancelled);
    expect(outboxRows.last.state, HermesOutboxState.queued);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'mounted Review keeps live search history identity and selection',
    (tester) async {
      final harness = await createHermesHarness(tester: tester);
      addTearDown(harness.db.close);
      final review = await harness.repository.queueText(
        conversationId: harness.conversation.id,
        text: 'mounted needle stays selected during review',
      );
      await harness.db
          .update(harness.db.hermesOutboxItems)
          .write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.needsReview),
              firstAttemptAt: Value(DateTime.utc(2026, 1, 1)),
              reasonCode: const Value(
                HermesOutboxReasonCode.retryWindowExpired,
              ),
            ),
          );

      await tester.pumpWidget(
        createTestApp(
          child: ChatScreen(conversationId: harness.conversation.id),
          overrides: harness.overrides,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
      await tester.pumpAndSettle();
      final searchBar = find.byType(ConversationSearchBar);
      final searchField = find.descendant(
        of: searchBar,
        matching: find.byType(TextField),
      );
      await tester.enterText(searchField, 'needle');
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(tester.element(searchBar))!;
      expect(find.text(l10n.matchCount(1, 1)), findsOneWidget);

      final historySelection = find.byType(SelectionArea);
      final selectionState = tester.state<SelectionAreaState>(historySelection);
      final selectedMessage = find.byKey(
        ValueKey('hermes-search-highlight-${review.localMessageId}'),
      );
      await tester.longPress(selectedMessage);
      await tester.pump();
      final selectionOverlay = selectionState.selectableRegion.selectionOverlay;
      expect(selectionOverlay, isNotNull);
      selectionState.selectableRegion.hideToolbar(false);

      await tester.tap(find.byKey(const ValueKey('hermes-review-button')));
      await tester.pumpAndSettle();

      expect(searchBar, findsOneWidget);
      expect(tester.widget<TextField>(searchField).controller!.text, 'needle');
      expect(find.text(l10n.matchCount(1, 1)), findsOneWidget);
      expect(
        tester.state<SelectionAreaState>(historySelection),
        same(selectionState),
      );
      expect(
        selectionState.selectableRegion.selectionOverlay,
        same(selectionOverlay),
      );
      expect(
        find.byKey(ValueKey('hermes-delivery-${review.localMessageId}')),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'far Review keeps the live query and exact search target after append',
    (tester) async {
      final harness = await createHermesHarness(tester: tester);
      addTearDown(harness.db.close);
      final review = await harness.repository.queueText(
        conversationId: harness.conversation.id,
        text: 'far uncertain delivery',
      );
      await harness.db
          .update(harness.db.hermesOutboxItems)
          .write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.needsReview),
              firstAttemptAt: Value(DateTime.utc(2026, 1, 1)),
              reasonCode: const Value(
                HermesOutboxReasonCode.retryWindowExpired,
              ),
            ),
          );
      final startedAt = DateTime.utc(2026, 1, 2);
      for (var index = 0; index < 35; index++) {
        await _insertHermesFixtureMessage(
          harness.db,
          MessagesCompanion.insert(
            conversationId: harness.conversation.id,
            content:
                'newer transcript entry $index '
                '${index == 34 ? 'live query needle ' : ''}'
                '${List.filled(18, 'padding ').join()}',
            role: MessageRole.assistant,
            status: MessageStatus.sent,
            createdAt: Value(startedAt.add(Duration(minutes: index))),
          ),
        );
      }

      await tester.pumpWidget(
        createTestApp(
          child: ChatScreen(conversationId: harness.conversation.id),
          overrides: harness.overrides,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
      await tester.pumpAndSettle();
      final searchBar = find.byType(ConversationSearchBar);
      final searchField = find.descendant(
        of: searchBar,
        matching: find.byType(TextField),
      );
      await tester.enterText(searchField, 'needle');
      await tester.pumpAndSettle();

      await _insertHermesFixtureMessage(
        harness.db,
        MessagesCompanion.insert(
          conversationId: harness.conversation.id,
          content: 'live append keeps the old Review index honest',
          role: MessageRole.assistant,
          status: MessageStatus.sent,
          createdAt: Value(startedAt.add(const Duration(hours: 1))),
        ),
      );
      await tester.pumpAndSettle();
      final searchTarget = tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .searchNavigationTarget;
      expect(searchTarget?.query, 'needle');
      expect(searchTarget?.messageId, isNot(review.localMessageId));

      await tester.tap(find.byKey(const ValueKey('hermes-review-button')));
      await tester.pumpAndSettle();

      expect(searchBar, findsOneWidget);
      expect(tester.widget<TextField>(searchField).controller!.text, 'needle');
      expect(
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .searchNavigationTarget,
        same(searchTarget),
      );
      expect(
        find.byKey(ValueKey('hermes-delivery-${review.localMessageId}')),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('settled invalid bindings are absent from delivery and review', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    final repository = harness.repository;
    final conversationId = harness.conversation.id;
    final invalid = [
      for (final text in ['Never attempted', 'Previously attempted'])
        await repository.queueText(conversationId: conversationId, text: text),
    ];
    final valid = await repository.queueText(
      conversationId: conversationId,
      text: 'Valid message to review',
    );
    for (final message in invalid) {
      await (harness.db.update(harness.db.hermesMessageBindings)
            ..where((row) => row.localMessageId.equals(message.localMessageId)))
          .write(
            const HermesMessageBindingsCompanion(
              direction: Value(HermesMessageDirection.inbound),
            ),
          );
    }
    final neverAttempted =
        (await (harness.db.select(harness.db.hermesMessageBindings)..where(
                  (row) =>
                      row.localMessageId.equals(invalid.first.localMessageId),
                ))
                .getSingle())
            .id;
    await (harness.db.update(
      harness.db.hermesOutboxItems,
    )..where((row) => row.messageBindingId.isNotValue(neverAttempted))).write(
      HermesOutboxItemsCompanion(
        state: const Value(HermesOutboxState.needsReview),
        firstAttemptAt: Value(DateTime.utc(2026, 1, 1)),
        reasonCode: const Value(HermesOutboxReasonCode.retryWindowExpired),
      ),
    );

    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: conversationId),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();
    final delivery = tester
        .widget<HermesChatInput>(find.byType(HermesChatInput))
        .deliveryDiagnostics!;
    final rows = await (harness.db.select(
      harness.db.hermesOutboxItems,
    )..orderBy([(row) => OrderingTerm.asc(row.id)])).get();
    expect(rows.take(2).map((row) => row.state), [
      HermesOutboxState.cancelled,
      HermesOutboxState.cancelled,
    ]);
    expect(delivery.messages.keys, [valid.localMessageId]);
    expect(delivery.needsReviewCount, 1);
    expect(delivery.blockedReviewMessageId, valid.localMessageId);

    final canceled = find.text('Canceled');
    final stopped = find.text('Stopped retrying');
    expect(canceled, findsNothing);
    expect(stopped, findsNothing);
    expect(
      find.text(
        'An older message needs review before this chat can send more.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('hermes-review-button')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(ValueKey('hermes-delivery-${valid.localMessageId}')),
      findsOneWidget,
    );
    for (final message in invalid) {
      expect(
        find.byKey(ValueKey('hermes-delivery-${message.localMessageId}')),
        findsNothing,
      );
    }
    expect(canceled, findsNothing);
    expect(stopped, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('offscreen review cancel stops only the head and unblocks next', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    await harness.repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'gateway-1',
            channels: [
              HermesTopologyChannel(
                channelId: 'channel-1',
                displayName: 'Hermes helper',
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );
    final old = await harness.repository.queueText(
      conversationId: harness.conversation.id,
      text: 'uncertain head must not be copied',
    );
    final oldRow = await harness.db
        .select(harness.db.hermesOutboxItems)
        .getSingle();
    await (harness.db.update(
      harness.db.hermesOutboxItems,
    )..where((row) => row.id.equals(oldRow.id))).write(
      HermesOutboxItemsCompanion(
        state: const Value(HermesOutboxState.needsReview),
        firstAttemptAt: Value(DateTime.utc(2026, 1, 1)),
        reasonCode: const Value(HermesOutboxReasonCode.retryWindowExpired),
      ),
    );
    final later = await harness.repository.queueText(
      conversationId: harness.conversation.id,
      text: 'later work proceeds once',
    );
    // Explicitly newer than both queued messages; see the note above.
    final queuedAt = await _messageCreatedAt(harness.db, later.localMessageId);
    for (var index = 0; index < 35; index++) {
      await _insertHermesFixtureMessage(
        harness.db,
        MessagesCompanion.insert(
          conversationId: harness.conversation.id,
          content:
              'newer long transcript entry $index '
              '${List.filled(18, 'padding ').join()}',
          role: MessageRole.assistant,
          status: MessageStatus.sent,
          createdAt: Value(queuedAt.add(Duration(minutes: index + 1))),
        ),
      );
    }

    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Needs review'), findsNothing);

    final focus = FocusManager.instance;
    final previousStrategy = focus.highlightStrategy;
    focus.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
    addTearDown(() => focus.highlightStrategy = previousStrategy);
    final reviewLabel = find.descendant(
      of: find.byKey(const ValueKey('hermes-review-button')),
      matching: find.text('Review'),
    );
    Focus.of(tester.element(reviewLabel)).requestFocus();
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    final cancel = find.byKey(ValueKey('hermes-cancel-${old.localMessageId}'));
    expect(cancel, findsOneWidget);
    for (var repeat = 0; repeat < 5; repeat++) {
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    }
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(
      (await harness.db.select(harness.db.hermesOutboxItems).get()).first.state,
      HermesOutboxState.needsReview,
      reason: 'activation on the explanation must not commit the decision',
    );
    expect(find.byType(Dialog), findsNothing);
    expect(find.byType(ChatScreen), findsOneWidget);
    final label = find.byKey(ValueKey('hermes-delivery-${old.localMessageId}'));
    final explanationFocus = Focus.of(tester.element(label));
    expect(focus.primaryFocus, same(explanationFocus));
    final share = find.byKey(
      ValueKey('hermes-share-text-${old.localMessageId}'),
    );
    final shareFocus = Focus.of(
      tester.element(
        find.descendant(of: share, matching: find.byIcon(AppIcons.share)),
      ),
    );
    final cancelLabel = find.descendant(
      of: cancel,
      matching: find.text("Don't send"),
    );
    final cancelFocus = Focus.of(tester.element(cancelLabel));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(focus.primaryFocus, same(shareFocus));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(focus.primaryFocus, same(cancelFocus));
    explanationFocus.requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(focus.primaryFocus, same(cancelFocus));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(find.text('Stopped retrying'), findsOneWidget);
    expect(find.text('Hermes may still reply.'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('hermes-review-blocked-message')),
      findsNothing,
    );
    final rows = await harness.db.select(harness.db.hermesOutboxItems).get();
    expect(rows, hasLength(2));
    expect(rows.first.id, oldRow.id);
    expect(rows.first.state, HermesOutboxState.cancelled);
    expect(rows.last.state, HermesOutboxState.queued);
    final next = (await harness.repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    expect(next.localMessageId, later.localMessageId);
    expect(next.clientMessageId, later.clientMessageId);
    expect(
      await harness.db.select(harness.db.hermesOutboxItems).get(),
      hasLength(2),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'review count and target follow non-head, head and final decisions',
    (tester) async {
      final harness = await createHermesHarness(tester: tester);
      addTearDown(harness.db.close);
      final messages = [
        for (var i = 0; i < 3; i++)
          await harness.repository.queueText(
            conversationId: harness.conversation.id,
            text: 'Review decision ${i + 1}',
          ),
      ];
      await harness.db
          .update(harness.db.hermesOutboxItems)
          .write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.needsReview),
              firstAttemptAt: Value(DateTime.utc(2026, 1, 1)),
              reasonCode: const Value(
                HermesOutboxReasonCode.retryWindowExpired,
              ),
            ),
          );
      await tester.pumpWidget(
        createTestApp(
          child: ChatScreen(conversationId: harness.conversation.id),
          overrides: harness.overrides,
        ),
      );
      await tester.pumpAndSettle();
      final banner = find.byKey(
        const ValueKey('hermes-review-blocked-message'),
      );
      final review = find.byKey(const ValueKey('hermes-review-button'));
      void count(String expected) =>
          expect(tester.widget<Text>(banner).data, expected);
      Finder cancel(int index) => find.byKey(
        ValueKey('hermes-cancel-${messages[index].localMessageId}'),
      );
      Future<void> decide(int index) async {
        await tester.ensureVisible(cancel(index));
        await tester.tap(cancel(index));
        await tester.pumpAndSettle();
      }

      Future<void> expectTarget(int index) async {
        await tester.tap(review);
        await tester.pumpAndSettle();
        final status = find.byKey(
          ValueKey('hermes-delivery-${messages[index].localMessageId}'),
        );
        expect(
          FocusManager.instance.primaryFocus,
          same(Focus.of(tester.element(status))),
        );
      }

      count('3 older messages need review before this chat can send more.');
      await decide(2);
      count('2 older messages need review before this chat can send more.');
      await expectTarget(0);
      await decide(0);
      count('An older message needs review before this chat can send more.');
      await expectTarget(1);
      await decide(1);
      expect(banner, findsNothing);
      expect(review, findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('archive while send-again dialog is open adds no message', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    final old = await harness.repository.queueText(
      conversationId: harness.conversation.id,
      text: 'do not send after archive',
    );
    await harness.db
        .update(harness.db.hermesOutboxItems)
        .write(
          HermesOutboxItemsCompanion(
            state: const Value(HermesOutboxState.needsReview),
            firstAttemptAt: Value(DateTime.utc(2026, 1, 1)),
            reasonCode: const Value(HermesOutboxReasonCode.retryWindowExpired),
          ),
        );
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey('hermes-send-again-${old.localMessageId}')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Send again?'), findsOneWidget);

    await harness.db
        .update(harness.db.hermesChannelBindings)
        .write(
          const HermesChannelBindingsCompanion(
            availability: Value(HermesChannelAvailability.archived),
          ),
        );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-confirm-send-again')));
    await tester.pumpAndSettle();

    expect(await harness.db.select(harness.db.messages).get(), hasLength(1));
    expect(
      await harness.db.select(harness.db.hermesMessageBindings).get(),
      hasLength(1),
    );
    final binding = await harness.db
        .select(harness.db.hermesMessageBindings)
        .getSingle();
    final outbox = await harness.db
        .select(harness.db.hermesOutboxItems)
        .getSingle();
    expect(outbox.state, HermesOutboxState.needsReview);
    expect(binding.localMessageId, old.localMessageId);
    expect(outbox.messageBindingId, binding.id);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('local delete while send-again dialog is open stays deleted', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    final old = await harness.repository.queueText(
      conversationId: harness.conversation.id,
      text: 'deleted work stays deleted',
    );
    await harness.db
        .update(harness.db.hermesOutboxItems)
        .write(
          HermesOutboxItemsCompanion(
            state: const Value(HermesOutboxState.needsReview),
            firstAttemptAt: Value(DateTime.utc(2026, 1, 1)),
            reasonCode: const Value(HermesOutboxReasonCode.retryWindowExpired),
          ),
        );
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey('hermes-send-again-${old.localMessageId}')),
    );
    await tester.pumpAndSettle();

    await harness.repository.deleteConversationLocally(harness.conversation.id);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-confirm-send-again')));
    await tester.pumpAndSettle();

    final conversation = await (harness.db.select(
      harness.db.conversations,
    )..where((row) => row.id.equals(harness.conversation.id))).getSingle();
    expect(conversation.isDeleted, isTrue);
    expect(await harness.db.select(harness.db.messages).get(), isEmpty);
    expect(
      await harness.db.select(harness.db.hermesMessageBindings).get(),
      isEmpty,
    );
    expect(
      await harness.db.select(harness.db.hermesOutboxItems).get(),
      isEmpty,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('full Hermes screen matrix stays usable without overflow', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await harness.repository.renameConversationLocally(
      harness.conversation.id,
      'A very long Hermes helper name that must stay readable '
      'across narrow and wide screens without hiding search',
    );
    await harness.repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'gateway-1',
            channels: [
              HermesTopologyChannel(
                channelId: 'channel-1',
                displayName: 'Hermes helper',
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );
    final review = await harness.repository.queueText(
      conversationId: harness.conversation.id,
      text:
          'This long message may already be running and needs a clear choice.',
    );
    await harness.db
        .update(harness.db.hermesOutboxItems)
        .write(
          HermesOutboxItemsCompanion(
            state: const Value(HermesOutboxState.needsReview),
            firstAttemptAt: Value(DateTime.utc(2026, 1, 1)),
            reasonCode: const Value(HermesOutboxReasonCode.retryWindowExpired),
          ),
        );
    final startedAt = DateTime.utc(2026, 1, 2);
    for (var index = 0; index < 30; index++) {
      await _insertHermesFixtureMessage(
        harness.db,
        MessagesCompanion.insert(
          conversationId: harness.conversation.id,
          content:
              'Representative matrix message $index with a long label '
              '${index == 29 ? 'and a searchable needle ' : ''}'
              '${List.filled(12, 'padding ').join()}',
          role: index.isEven ? MessageRole.user : MessageRole.assistant,
          status: MessageStatus.sent,
          createdAt: Value(startedAt.add(Duration(minutes: index))),
        ),
      );
    }

    Widget reviewApp({
      required ThemeData theme,
      required Locale locale,
      required double textScale,
      required bool reducedMotion,
      required bool desktop,
      TextDirection? textDirection,
    }) {
      return RepaintBoundary(
        key: _reviewCaptureBoundary,
        child: createTestApp(
          locale: locale,
          theme: theme,
          overrides: harness.overrides,
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(textScale),
                disableAnimations: reducedMotion,
                accessibleNavigation: reducedMotion,
              ),
              child: AppCanvas(
                child: Directionality(
                  textDirection: textDirection ?? Directionality.of(context),
                  child: desktop
                      ? Scaffold(
                          body: ChatScreen(
                            conversationId: harness.conversation.id,
                            desktopEmbedded: true,
                          ),
                        )
                      : ChatScreen(conversationId: harness.conversation.id),
                ),
              ),
            ),
          ),
        ),
      );
    }

    final cases =
        <
          ({
            String name,
            Size size,
            ThemeData theme,
            Locale locale,
            double textScale,
            bool reducedMotion,
            bool desktop,
          })
        >[
          (
            name: 'mobile-light-rtl-scale2-reduced',
            size: const Size(320, 720),
            theme: AppTheme.fromSeed(
              AccentPresets.all[5].color,
              Brightness.light,
            ),
            locale: const Locale('ar'),
            textScale: 2,
            reducedMotion: true,
            desktop: false,
          ),
          (
            name: 'mobile-dark-ltr',
            size: const Size(320, 720),
            theme: AppTheme.fromSeed(
              AccentPresets.all[7].color,
              Brightness.dark,
            ),
            locale: const Locale('en'),
            textScale: 1,
            reducedMotion: false,
            desktop: false,
          ),
          (
            name: 'desktop-light-rtl-scale2',
            size: const Size(1000, 720),
            theme: AppTheme.fromSeed(
              AccentPresets.all[5].color,
              Brightness.light,
            ),
            locale: const Locale('ar'),
            textScale: 2,
            reducedMotion: false,
            desktop: true,
          ),
          (
            name: 'desktop-dark-ltr-reduced',
            size: const Size(1200, 800),
            theme: AppTheme.fromSeed(
              AccentPresets.all[7].color,
              Brightness.dark,
            ),
            locale: const Locale('en'),
            textScale: 1,
            reducedMotion: true,
            desktop: true,
          ),
        ];

    for (final current in cases) {
      tester.view.physicalSize = current.size;
      await tester.pumpWidget(
        reviewApp(
          theme: current.theme,
          locale: current.locale,
          textScale: current.textScale,
          reducedMotion: current.reducedMotion,
          desktop: current.desktop,
        ),
      );
      await tester.pumpAndSettle();
      final layoutError = tester.takeException();
      expect(layoutError, isNull, reason: current.name);
      expect(find.byType(HermesMessageHistory), findsOneWidget);
      expect(find.byType(HermesChatInput), findsOneWidget);
      expect(find.byType(SelectionArea), findsOneWidget);
      expect(
        MediaQuery.of(
          tester.element(find.byType(HermesChatInput)),
        ).disableAnimations,
        current.reducedMotion,
      );
      if (current.locale.languageCode == 'ar') {
        expect(
          Directionality.of(tester.element(find.byType(HermesChatInput))),
          TextDirection.rtl,
        );
      }

      if (current.name == 'mobile-light-rtl-scale2-reduced') {
        await tester.tap(find.byKey(const ValueKey('hermes-review-button')));
        await tester.pump();
        expect(
          find.byKey(ValueKey('hermes-delivery-${review.localMessageId}')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }

      if (current.name == 'desktop-dark-ltr-reduced') {
        final searchButton = find.byKey(const ValueKey('hermes-search-button'));
        var searchFocused = false;
        for (var step = 0; step < 50 && !searchFocused; step++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          final focusedContext = FocusManager.instance.primaryFocus?.context;
          searchFocused =
              focusedContext != null &&
              find
                  .ancestor(
                    of: find.byElementPredicate(
                      (element) => identical(element, focusedContext),
                    ),
                    matching: searchButton,
                  )
                  .evaluate()
                  .isNotEmpty;
        }
        expect(searchFocused, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(find.byType(ConversationSearchBar), findsOneWidget);
        final searchField = find.descendant(
          of: find.byType(ConversationSearchBar),
          matching: find.byType(TextField),
        );
        await tester.enterText(searchField, 'needle');
        await tester.pumpAndSettle();
        expect(find.textContaining('searchable needle'), findsOneWidget);
        final visibleText = find.textContaining(
          'Representative matrix message 29',
        );
        await tester.longPress(visibleText);
        await tester.pump();
        expect(tester.takeException(), isNull);
        if (_captureOutboxReviewImages) {
          await _captureHermesReviewPng(
            tester,
            'desktop-dark-search-selection.png',
          );
        }
      }

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    }

    if (_captureOutboxReviewImages) {
      tester.view.physicalSize = const Size(320, 720);
      await tester.pumpWidget(
        reviewApp(
          theme: AppTheme.fromSeed(
            AccentPresets.all[5].color,
            Brightness.light,
          ),
          locale: const Locale('en'),
          textScale: 2,
          reducedMotion: true,
          desktop: false,
          textDirection: TextDirection.rtl,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('hermes-review-button')));
      await tester.pump();
      await _captureHermesReviewPng(
        tester,
        'mobile-light-rtl-review-textscale2.png',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));

      await tester.pumpWidget(
        reviewApp(
          theme: AppTheme.fromSeed(AccentPresets.all[7].color, Brightness.dark),
          locale: const Locale('en'),
          textScale: 1,
          reducedMotion: true,
          desktop: false,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('hermes-review-button')));
      await tester.pump();
      await tester.tap(
        find.byKey(ValueKey('hermes-send-again-${review.localMessageId}')),
      );
      await tester.pumpAndSettle();
      await _captureHermesReviewPng(
        tester,
        'mobile-dark-send-again-dialog.png',
      );
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('review and send-again actions keep readable surface contrast', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    final review = await harness.repository.queueText(
      conversationId: harness.conversation.id,
      text: 'review this uncertain delivery',
    );
    await harness.db
        .update(harness.db.hermesOutboxItems)
        .write(
          HermesOutboxItemsCompanion(
            state: const Value(HermesOutboxState.needsReview),
            firstAttemptAt: Value(DateTime.utc(2026, 1, 1)),
            reasonCode: const Value(HermesOutboxReasonCode.retryWindowExpired),
          ),
        );

    final amber = AccentPresets.all.singleWhere(
      (preset) => preset.name == 'Amber',
    );
    final presets = [
      amber,
      ...AccentPresets.all.where((preset) => preset != amber),
    ];
    for (final preset in presets) {
      for (final brightness in const [Brightness.light, Brightness.dark]) {
        final theme = AppTheme.fromSeed(preset.color, brightness);
        final chroma = theme.extension<AppChroma>()!;
        await tester.pumpWidget(
          createTestApp(
            theme: theme,
            overrides: harness.overrides,
            child: AppCanvas(
              child: ChatScreen(conversationId: harness.conversation.id),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final reviewFinder = find.byKey(const ValueKey('hermes-review-button'));
        final reviewButton = tester.widget<TextButton>(reviewFinder);
        _expectButtonContrast(
          button: reviewButton,
          context: tester.element(reviewFinder),
          surface: chroma.canvas,
          description: '${preset.name} $brightness review',
        );

        await tester.tap(reviewFinder);
        await tester.pump();
        final sendAgainButton = tester.widget<TextButton>(
          find.descendant(
            of: find.byKey(
              ValueKey('hermes-send-again-${review.localMessageId}'),
            ),
            matching: find.byType(TextButton),
          ),
        );
        sendAgainButton.onPressed!();
        await tester.pumpAndSettle();
        final dialog = find.byType(AlertDialog);
        final cancelFinder = find.descendant(
          of: dialog,
          matching: find.widgetWithText(TextButton, 'Cancel'),
        );
        final cancelButton = tester.widget<TextButton>(cancelFinder);
        final dialogBackground = tester
            .widgetList<Material>(
              find.descendant(of: dialog, matching: find.byType(Material)),
            )
            .singleWhere((material) => material.type == MaterialType.card)
            .color!;
        _expectButtonContrast(
          button: cancelButton,
          context: tester.element(cancelFinder),
          surface: dialogBackground,
          description: '${preset.name} $brightness dialog cancel',
        );
        final confirmFinder = find.byKey(
          const ValueKey('hermes-confirm-send-again'),
        );
        final confirmButton = tester.widget<FilledButton>(confirmFinder);
        _expectButtonContrast(
          button: confirmButton,
          context: tester.element(confirmFinder),
          surface: dialogBackground,
          description: '${preset.name} $brightness confirm',
        );
        await tester.tap(cancelFinder);
        await tester.pumpAndSettle();
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('known archived chat disables sending but keeps draft text', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('hermes-text-field'));
    await tester.enterText(field, 'draft stays local');

    await (harness.db.update(harness.db.hermesChannelBindings)
          ..where((row) => row.conversationId.equals(harness.conversation.id)))
        .write(
          const HermesChannelBindingsCompanion(
            availability: Value(HermesChannelAvailability.archived),
          ),
        );
    await tester.pumpAndSettle();

    expect(find.text('This chat is archived.'), findsOneWidget);
    expect(tester.widget<TextField>(field).enabled, isFalse);
    expect(
      tester.widget<TextField>(field).controller!.text,
      'draft stays local',
    );
    expect(
      tester
          .widget<ComposerActionTarget>(
            find.byKey(const ValueKey('hermes-send-button')),
          )
          .onActivate,
      isNull,
    );
    await (harness.db.update(harness.db.hermesChannelBindings)
          ..where((row) => row.conversationId.equals(harness.conversation.id)))
        .write(
          const HermesChannelBindingsCompanion(
            availability: Value(HermesChannelAvailability.missing),
          ),
        );
    await tester.pumpAndSettle();
    expect(
      find.text(
        'This Hermes chat is no longer available. Your saved messages are still here.',
      ),
      findsOneWidget,
    );
    expect(
      tester.widget<TextField>(field).controller!.text,
      'draft stays local',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('unknown existing conversation stays on the restricted shell', (
    tester,
  ) async {
    final pending = StreamController<Conversation?>();
    addTearDown(pending.close);
    await tester.pumpWidget(
      createTestApp(
        child: const ChatScreen(conversationId: 99),
        overrides: [
          liveConversationProvider(99).overrideWith((_) => pending.stream),
          selectedModelProvider.overrideWith(
            (_) => throw StateError('loading read selected model'),
          ),
          filePickerServiceProvider.overrideWith(
            (_) => throw StateError('loading read file picker'),
          ),
          chatStreamingServiceProvider.overrideWith(
            (_) => throw StateError('loading read streaming service'),
          ),
        ],
      ),
    );
    await tester.pump();

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(HermesChatInput), findsNothing);
    expect(find.byType(ChatInput), findsNothing);
    expect(find.byType(ChatAppBar), findsNothing);
  });

  testWidgets('Hermes menu deletes the saved chat for a signed-out user', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    final renamer = _ConfirmingChannelRenamer();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      createTestApp(
        child: _ConversationMenuHarness(conversation: harness.conversation),
        overrides: [
          ...harness.overrides,
          hermesChannelRenamerProvider.overrideWithValue(renamer),
          chatEngineCatalogProvider.overrideWith(
            (_) => Stream.value(const ChatEngineCatalog(agents: [])),
          ),
          hermesConversationUsesE2eProvider.overrideWithValue(
            (_) async => false,
          ),
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.unconfigured,
          ),
        ],
      ),
    );
    final l10n = AppLocalizations.of(
      tester.element(find.byKey(const ValueKey('open-hermes-menu'))),
    )!;

    await tester.tap(find.byKey(const ValueKey('open-hermes-menu')));
    await tester.pumpAndSettle();
    expect(find.text(l10n.rename), findsOneWidget);
    expect(find.text(l10n.delete), findsOneWidget);
    expect(find.text(l10n.addBookmark), findsOneWidget);
    expect(find.text(l10n.runtimeProjectsMoveChat), findsNothing);
    expect(find.text(l10n.export), findsOneWidget);
    expect(find.text(l10n.technicalInfo), findsNothing);

    await tester.tap(find.text(l10n.rename));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Local helper name');
    await tester.tap(find.text(l10n.save));
    await tester.pumpAndSettle();
    var stored = await (harness.db.select(
      harness.db.conversations,
    )..where((row) => row.id.equals(harness.conversation.id))).getSingle();
    // The relay confirms first; only then do both local names move together.
    expect(renamer.confirmed, ['Local helper name']);
    expect(stored.title, 'Local helper name');
    expect(
      (await harness.db.select(harness.db.hermesChannelBindings).getSingle())
          .displayName,
      'Local helper name',
    );

    await tester.tap(find.byKey(const ValueKey('open-hermes-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.delete));
    await tester.pumpAndSettle();
    final confirmation = find.byType(AlertDialog);
    expect(confirmation, findsOneWidget);
    expect(
      find.descendant(
        of: confirmation,
        matching: find.text(l10n.hermesDeleteChatTitle),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: confirmation,
        matching: find.text(l10n.agentDeleteChatKeepsAgent(l10n.hermesAgent)),
      ),
      findsOneWidget,
    );
    final deleteAction = find.descendant(
      of: confirmation,
      matching: find.widgetWithText(TextButton, l10n.delete),
    );
    expect(deleteAction, findsOneWidget);
    await tester.tap(deleteAction);
    await tester.pumpAndSettle();
    stored = await (harness.db.select(
      harness.db.conversations,
    )..where((row) => row.id.equals(harness.conversation.id))).getSingle();
    expect(stored.isDeleted, isTrue);
    expect(find.text(l10n.failedToDeleteConversations), findsNothing);
    expect(find.text(l10n.agentChatDeleted(l10n.hermesAgent)), findsOneWidget);
    expect(logs.join(), contains('reason=legacy_sign_in_required'));
    expect(logs.join(), contains('ui.hermes_chat_action.ok'));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('Hermes row hides agent decoration but shows its bookmark', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    await (harness.db.update(
      harness.db.conversations,
    )..where((row) => row.id.equals(harness.conversation.id))).write(
      const ConversationsCompanion(
        emoji: Value('🤖'),
        modelId: Value('poisoned-model'),
        providerId: Value('poisoned-provider'),
        isBookmarked: Value(true),
        isAgentic: Value(true),
      ),
    );
    final poisoned = await (harness.db.select(
      harness.db.conversations,
    )..where((row) => row.id.equals(harness.conversation.id))).getSingle();

    await tester.pumpWidget(
      createTestApp(
        child: Scaffold(
          body: ConversationRow(
            conversation: poisoned,
            onTap: () {},
            onContextMenu: (_) {},
            onDelete: () async => true,
          ),
        ),
        overrides: harness.overrides,
      ),
    );
    await tester.pump();

    expect(find.byType(ConversationAgentBadge), findsNothing);
    expect(find.text('🤖'), findsNothing);
    // A Hermes bookmark is a real, device-local choice, not poisoned state.
    expect(find.byIcon(AppIcons.starFilled), findsOneWidget);
    // Unsubscribe the live preview before Drift closes the database.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'mounted agent identity and conversation rename/delete stay live',
    (tester) async {
      final harness = await createHermesHarness(tester: tester);
      addTearDown(harness.db.close);
      await tester.pumpWidget(
        createTestApp(
          child: ChatScreen(conversationId: harness.conversation.id),
          overrides: harness.overrides,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(harness.conversation.title), findsOneWidget);

      await harness.repository.renameConversationLocally(
        harness.conversation.id,
        'Live local title',
      );
      await tester.pumpAndSettle();
      expect(find.text('Live local title'), findsOneWidget);
      final renamed = await (harness.db.select(
        harness.db.conversations,
      )..where((row) => row.id.equals(harness.conversation.id))).getSingle();
      expect(renamed.title, 'Live local title');

      await harness.repository.deleteConversationLocally(
        harness.conversation.id,
      );
      await tester.pumpAndSettle();
      expect(find.byType(HermesChatInput), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('disposing old Hermes chat keeps a successor marked open', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();

    harness.lifecycle.setCurrentConversation(999);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));

    expect(harness.lifecycle.currentOpenConversationId, 999);
  });

  testWidgets('failed Hermes read re-arms for the next live update', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    // Read admission needs a painted transcript, including in failure tests.
    await _insertHermesFixtureMessage(
      harness.db,
      MessagesCompanion.insert(
        conversationId: harness.conversation.id,
        content: 'Synthetic previously received answer',
        role: MessageRole.assistant,
        status: MessageStatus.sent,
      ),
    );
    final commands = _FlakyReadCommands();
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: [
          ...harness.overrides,
          conversationCommandsProvider.overrideWithValue(commands),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    expect(commands.readAttempts, 1);

    // Fail after startup settles, so unrelated startup frames cannot retry
    // before the live update that this test is meant to exercise.
    commands.firstRead.completeError(StateError('first read fails'));
    await tester.pump();
    expect(commands.readAttempts, 1);

    // Emit the same unread timestamp again. A stale in-flight marker would
    // suppress this retry, so only a properly re-armed failure path reaches 2.
    await (harness.db.update(harness.db.conversations)
          ..where((row) => row.id.equals(harness.conversation.id)))
        .write(const ConversationsCompanion(emoji: Value('read-retry')));
    await tester.pumpAndSettle();

    expect(commands.readAttempts, 2);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('existing Hermes history opens at the newest message', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    final startedAt = DateTime.utc(2026, 1, 1);
    final padding = List.filled(12, 'long plain text ').join();
    for (var index = 0; index < 40; index++) {
      await _insertHermesFixtureMessage(
        harness.db,
        MessagesCompanion.insert(
          conversationId: harness.conversation.id,
          content: 'history $index $padding',
          role: index.isEven ? MessageRole.user : MessageRole.assistant,
          status: MessageStatus.sent,
          createdAt: Value(startedAt.add(Duration(minutes: index))),
        ),
      );
    }

    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('history 39'), findsOneWidget);
    expect(find.textContaining('history 0'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('global search target jumps to and highlights a Hermes message', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    final startedAt = DateTime.utc(2026, 1, 1);
    final padding = List.filled(12, 'long plain text ').join();
    late final int targetId;
    for (var index = 0; index < 40; index++) {
      final id = await _insertHermesFixtureMessage(
        harness.db,
        MessagesCompanion.insert(
          conversationId: harness.conversation.id,
          content: index == 2
              ? 'old searchable Hermes needle'
              : 'history $index $padding',
          role: index.isEven ? MessageRole.user : MessageRole.assistant,
          status: MessageStatus.sent,
          createdAt: Value(startedAt.add(Duration(minutes: index))),
        ),
      );
      if (index == 2) targetId = id;
    }

    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(
          conversationId: harness.conversation.id,
          searchNavigationTarget: SearchNavigationTarget(
            conversationId: harness.conversation.id,
            messageId: targetId,
            query: 'needle',
          ),
        ),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();

    final highlight = find.byKey(ValueKey('hermes-search-highlight-$targetId'));
    expect(highlight, findsOneWidget);
    expect(
      tester.widget<Text>(highlight).textSpan!.toPlainText(),
      'old searchable Hermes needle',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('Hermes toolbar close and send clear live search state', (
    tester,
  ) async {
    final harness = await createHermesHarness(
      tester: tester,
      transferReview: true,
    );
    addTearDown(harness.db.close);
    final messageId = await _insertHermesFixtureMessage(
      harness.db,
      MessagesCompanion.insert(
        conversationId: harness.conversation.id,
        content: 'find this Hermes needle',
        role: MessageRole.assistant,
        status: MessageStatus.sent,
      ),
    );
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();

    Future<void> openAndFindNeedle() async {
      await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
      await tester.pumpAndSettle();
      final bar = find.byType(ConversationSearchBar);
      final field = find.descendant(of: bar, matching: find.byType(TextField));
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      await tester.enterText(field, 'needle');
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('hermes-search-highlight-$messageId')),
        findsOneWidget,
      );
    }

    await openAndFindNeedle();
    await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
    await tester.pumpAndSettle();
    expect(find.byType(ConversationSearchBar), findsNothing);
    expect(
      find.byKey(ValueKey('hermes-search-highlight-$messageId')),
      findsNothing,
    );

    await openAndFindNeedle();
    await tester.enterText(
      find.byKey(const ValueKey('hermes-text-field')),
      'send closes search',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await settleHermesSend(tester);
    await tester.pumpAndSettle();
    expect(find.byType(ConversationSearchBar), findsNothing);
    expect(
      find.byKey(ValueKey('hermes-search-highlight-$messageId')),
      findsNothing,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('open Hermes search tracks live transcript changes', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    final startedAt = DateTime.utc(2026, 1, 1);
    await _insertHermesFixtureMessage(
      harness.db,
      MessagesCompanion.insert(
        conversationId: harness.conversation.id,
        content: 'needle one',
        role: MessageRole.assistant,
        status: MessageStatus.sent,
        createdAt: Value(startedAt),
      ),
    );
    final fillerMessageId = await _insertHermesFixtureMessage(
      harness.db,
      MessagesCompanion.insert(
        conversationId: harness.conversation.id,
        content: 'plain filler',
        role: MessageRole.user,
        status: MessageStatus.sent,
        createdAt: Value(startedAt.add(const Duration(minutes: 1))),
      ),
    );
    final secondMessageId = await _insertHermesFixtureMessage(
      harness.db,
      MessagesCompanion.insert(
        conversationId: harness.conversation.id,
        content: 'needle two',
        role: MessageRole.assistant,
        status: MessageStatus.sent,
        createdAt: Value(startedAt.add(const Duration(minutes: 2))),
      ),
    );

    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
    await tester.pumpAndSettle();
    final bar = find.byType(ConversationSearchBar);
    final field = find.descendant(of: bar, matching: find.byType(TextField));
    final l10n = AppLocalizations.of(tester.element(bar))!;
    await tester.enterText(field, 'needle');
    await tester.pumpAndSettle();
    expect(find.text(l10n.matchCount(1, 2)), findsOneWidget);

    await tester.tap(find.byTooltip(l10n.nextMatch));
    await tester.pumpAndSettle();
    expect(find.text(l10n.matchCount(2, 2)), findsOneWidget);
    expect(
      find.byKey(ValueKey('hermes-search-highlight-$secondMessageId')),
      findsOneWidget,
    );

    await harness.repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: 'channel-1',
          eventId: 'live-search-event',
          relayMessageId: 'live-search-relay',
          sequence: 1,
          direction: HermesMessageDirection.inbound,
          text: 'needle three',
          createdAt: startedAt.add(const Duration(minutes: 3)),
        ),
      ],
    );
    await tester.pumpAndSettle();
    final messages =
        await (harness.db.select(harness.db.messages)..where(
              (row) => row.conversationId.equals(harness.conversation.id),
            ))
            .get();
    final thirdMessageId = messages
        .singleWhere((message) => message.content == 'needle three')
        .id;
    expect(find.text(l10n.matchCount(2, 3)), findsOneWidget);
    expect(
      find.byKey(ValueKey('hermes-search-highlight-$secondMessageId')),
      findsOneWidget,
    );

    await (harness.db.update(harness.db.messages)
          ..where((row) => row.id.equals(fillerMessageId)))
        .write(const MessagesCompanion(isDeleted: Value(true)));
    await tester.pumpAndSettle();
    expect(find.text(l10n.matchCount(2, 3)), findsOneWidget);

    await tester.tap(find.byTooltip(l10n.nextMatch));
    await tester.pumpAndSettle();
    expect(find.text(l10n.matchCount(3, 3)), findsOneWidget);
    expect(
      find.byKey(ValueKey('hermes-search-highlight-$thirdMessageId')),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'same-second follow-up stays unread until the transcript resumes',
    (tester) async {
      final harness = await createHermesHarness(tester: tester);
      addTearDown(harness.db.close);
      final at = DateTime.utc(2026, 11, 7, 12);
      Future<void> receive(int sequence) =>
          harness.repository.applyRemoteEventBatch(
            gatewayId: 'gateway-1',
            nextCursor: sequence,
            events: [
              HermesRemoteEvent(
                kind: HermesRemoteEventKind.message,
                channelId: 'channel-1',
                eventId: 'same-second-event-$sequence',
                relayMessageId: 'same-second-relay-$sequence',
                sequence: sequence,
                direction: HermesMessageDirection.inbound,
                text: 'Synthetic answer $sequence',
                createdAt: at,
              ),
            ],
          );
      await receive(1);
      await tester.pumpWidget(
        createTestApp(
          child: ChatScreen(conversationId: harness.conversation.id),
          overrides: harness.overrides,
        ),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HermesChatInput)),
      );
      Future<Set<int>> unread() => container
          .read(conversationUnreadReaderProvider)
          .watchUnseenHermesConversationIds()
          .first;
      expect(await unread(), isEmpty);
      final first = await harness.db.select(harness.db.messages).getSingle();

      harness.lifecycle.foreground = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      try {
        await receive(2);
        await tester.pumpAndSettle();
        expect(await unread(), {harness.conversation.id});
        final cursor = await harness.db
            .select(harness.db.conversationReadCursors)
            .getSingle();
        expect(cursor.messageId, first.id);
      } finally {
        harness.lifecycle.foreground = true;
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }
      await tester.pumpAndSettle();
      expect(find.text('Synthetic answer 2'), findsOneWidget);
      expect(await unread(), isEmpty);
      final cursor = await harness.db
          .select(harness.db.conversationReadCursors)
          .getSingle();
      expect(cursor.messageId, greaterThan(first.id));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('outgoing and incoming text stay read while Hermes is open', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('hermes-text-field')),
      'outgoing while open',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await tester.pumpAndSettle();
    var stored = await (harness.db.select(
      harness.db.conversations,
    )..where((row) => row.id.equals(harness.conversation.id))).getSingle();
    expect(stored.updatedAt.isAfter(stored.lastReadAt!), isFalse);

    final futureRelayTime = DateTime.now().toUtc().add(
      const Duration(minutes: 5),
    );
    await harness.repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: 'channel-1',
          eventId: 'event-1',
          relayMessageId: 'relay-1',
          sequence: 1,
          direction: HermesMessageDirection.inbound,
          text: 'incoming while open',
          createdAt: futureRelayTime,
        ),
      ],
    );
    await tester.pumpAndSettle();
    stored = await (harness.db.select(
      harness.db.conversations,
    )..where((row) => row.id.equals(harness.conversation.id))).getSingle();
    expect(stored.updatedAt.isAfter(stored.lastReadAt!), isFalse);
    expect(find.text('incoming while open'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('an in-flight read cannot consume a background Hermes message', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    // Read admission needs a painted transcript, including in failure tests.
    await _insertHermesFixtureMessage(
      harness.db,
      MessagesCompanion.insert(
        conversationId: harness.conversation.id,
        content: 'Synthetic previously received answer',
        role: MessageRole.assistant,
        status: MessageStatus.sent,
      ),
    );
    final commands = _BlockingReadCommands(
      KindAwareConversationCommands(
        localRepository: () => ConversationRepositoryImpl(harness.db),
        hermesRepository: () => harness.repository,
        // This test only exercises the read path; a renamer without a relay
        // repository refuses any rename instead of reaching the network.
        hermesRenamer: () => const LeasedHermesChannelRenamer(null),
      ),
    );
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: [
          ...harness.overrides,
          conversationCommandsProvider.overrideWithValue(commands),
        ],
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.runAsync(
      () => commands.entered.future.timeout(const Duration(seconds: 1)),
    );

    harness.lifecycle.foreground = false;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    final nowUtc = DateTime.now().toUtc();
    final laterMessageAt = DateTime.utc(
      nowUtc.year,
      nowUtc.month,
      nowUtc.day,
      nowUtc.hour,
      nowUtc.minute,
      nowUtc.second,
    ).add(const Duration(minutes: 5));
    await harness.repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: 'channel-1',
          eventId: 'read-race-event',
          relayMessageId: 'read-race-relay',
          sequence: 1,
          direction: HermesMessageDirection.inbound,
          text: 'must remain unread',
          createdAt: laterMessageAt,
        ),
      ],
    );
    commands.release();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();

    final stored = await (harness.db.select(
      harness.db.conversations,
    )..where((row) => row.id.equals(harness.conversation.id))).getSingle();
    expect(stored.updatedAt.toUtc(), laterMessageAt);
    expect(stored.updatedAt.isAfter(stored.lastReadAt!), isTrue);

    harness.lifecycle.foreground = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('Hermes received in the background stays unread until resume', (
    tester,
  ) async {
    final harness = await createHermesHarness(tester: tester);
    addTearDown(harness.db.close);
    // Read admission needs a painted transcript, including in failure tests.
    await _insertHermesFixtureMessage(
      harness.db,
      MessagesCompanion.insert(
        conversationId: harness.conversation.id,
        content: 'Synthetic previously received answer',
        role: MessageRole.assistant,
        status: MessageStatus.sent,
      ),
    );
    addTearDown(() {
      if (tester.binding.lifecycleState == AppLifecycleState.paused) {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      }
      if (tester.binding.lifecycleState == AppLifecycleState.hidden) {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
      }
      if (tester.binding.lifecycleState == AppLifecycleState.inactive ||
          tester.binding.lifecycleState == AppLifecycleState.detached) {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }
    });
    await tester.pumpWidget(
      createTestApp(
        child: ChatScreen(conversationId: harness.conversation.id),
        overrides: harness.overrides,
      ),
    );
    await tester.pumpAndSettle();
    harness.lifecycle.foreground = false;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);

    await harness.repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: 'channel-1',
          eventId: 'background-event',
          relayMessageId: 'background-relay',
          sequence: 1,
          direction: HermesMessageDirection.inbound,
          text: 'background message',
          createdAt: DateTime.now().toUtc().add(const Duration(minutes: 5)),
        ),
      ],
    );
    await tester.pumpAndSettle();
    var stored = await (harness.db.select(
      harness.db.conversations,
    )..where((row) => row.id.equals(harness.conversation.id))).getSingle();
    expect(stored.updatedAt.isAfter(stored.lastReadAt!), isTrue);

    harness.lifecycle.foreground = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    stored = await (harness.db.select(
      harness.db.conversations,
    )..where((row) => row.id.equals(harness.conversation.id))).getSingle();
    expect(stored.updatedAt.isAfter(stored.lastReadAt!), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('a focus request prefills only a composer with nothing to lose', (
    tester,
  ) async {
    Widget app(int focusRequest, String? prefill) => createTestApp(
      overrides: const [],
      child: Scaffold(
        body: HermesChatInput(
          onSend: (_) async {},
          focusRequest: focusRequest,
          focusPrefill: prefill,
        ),
      ),
    );

    await tester.pumpWidget(app(0, '1, 3'));
    await tester.pump();
    final field = find.byKey(const ValueKey('hermes-text-field'));
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);

    await tester.pumpWidget(app(1, '1, 3'));
    await tester.pump();
    expect(tester.widget<TextField>(field).controller!.text, '1, 3');

    await tester.enterText(field, 'draft stays exact');
    await tester.pump();
    await tester.pumpWidget(app(2, '7, 9'));
    await tester.pump();
    expect(
      tester.widget<TextField>(field).controller!.text,
      'draft stays exact',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'initialText fills the field without focus; only own edits are reported',
    (tester) async {
      final reports = <String>[];
      final sent = <String>[];
      Widget app({String? text = 'carried'}) => createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesChatInput(
            onSend: (text) async => sent.add(text),
            initialText: text,
            onTextChanged: reports.add,
          ),
        ),
      );

      await tester.pumpWidget(app());
      await tester.pump();
      final field = find.byKey(const ValueKey('hermes-text-field'));
      TextEditingController controller() =>
          tester.widget<TextField>(field).controller!;
      expect(controller().text, 'carried');
      expect(controller().selection, const TextSelection.collapsed(offset: 7));
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isFalse);
      expect(reports, isEmpty);

      await tester.enterText(field, 'carried!');
      await tester.pump();
      expect(reports, ['carried!']);

      // The owner text applies only when the composer is created.
      await tester.pumpWidget(app(text: 'other'));
      await tester.pump();
      expect(controller().text, 'carried!');
      expect(reports, ['carried!']);

      await tester.enterText(field, 'send me');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await tester.pumpAndSettle();
      // The accepted send clears the field itself: not a person's edit.
      expect(sent, ['send me']);
      expect(controller().text, isEmpty);
      expect(reports, ['carried!', 'send me']);

      await tester.enterText(field, 'left behind');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      expect(reports, ['carried!', 'send me', 'left behind']);
    },
  );

  testWidgets('typing does not rebuild the Hermes composer', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesChatInput(
            onSend: (_) async {},
            mediaPicker: _PresentationMediaPicker(),
          ),
        ),
      ),
    );
    await tester.pump();
    final field = find.byKey(const ValueKey('hermes-text-field'));
    await tester.tap(field);
    await tester.pump();

    // Widgets built by `build` are fresh instances on every rebuild, so
    // instance identity is a rebuild detector with no hooks.
    final before = tester.widget<PillTextField>(find.byType(PillTextField));
    await tester.enterText(field, 'hello');
    await tester.pump();
    final after = tester.widget<PillTextField>(find.byType(PillTextField));
    expect(
      identical(before, after),
      isTrue,
      reason: 'typing must not rebuild the composer',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('the Hermes send affordance still tracks draft emptiness', (
    tester,
  ) async {
    final sent = <String>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesChatInput(
            onSend: (text) async => sent.add(text),
            mediaPicker: _PresentationMediaPicker(),
          ),
        ),
      ),
    );
    await tester.pump();
    final field = find.byKey(const ValueKey('hermes-text-field'));
    final sendTarget = find.byKey(const ValueKey('hermes-send-button'));
    bool canSend() =>
        tester.widget<PillSendButton>(find.byType(PillSendButton)).canSend;
    expect(find.byTooltip('Record voice'), findsOneWidget);

    await tester.enterText(field, 'hi');
    await tester.pumpAndSettle();
    expect(canSend(), isTrue);
    expect(find.byTooltip('Record voice'), findsNothing);
    expect(
      tester.widget<ComposerActionTarget>(sendTarget).onActivate,
      isNotNull,
    );

    await tester.tap(sendTarget);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(sent, ['hi']);

    await tester.enterText(field, '');
    await tester.pumpAndSettle();
    expect(find.byTooltip('Record voice'), findsOneWidget);
    expect(
      tester.widget<ComposerActionTarget>(sendTarget).onActivate,
      isNotNull,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('a focus-request prefill lights the Hermes send affordance', (
    tester,
  ) async {
    Widget app(int focusRequest) => createTestApp(
      overrides: const [],
      child: Scaffold(
        body: HermesChatInput(
          onSend: (_) async {},
          focusRequest: focusRequest,
          focusPrefill: 'answer',
        ),
      ),
    );

    await tester.pumpWidget(app(0));
    await tester.pump();
    expect(find.byTooltip('Record voice'), findsOneWidget);

    await tester.pumpWidget(app(1));
    await tester.pump();
    expect(
      tester.widget<PillSendButton>(find.byType(PillSendButton)).canSend,
      isTrue,
      reason: 'a prefill written through the controller must light send',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
}

class _ConversationMenuHarness extends ConsumerWidget {
  const _ConversationMenuHarness({required this.conversation});

  final Conversation conversation;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      body: Center(
        child: FilledButton(
          key: const ValueKey('open-hermes-menu'),
          onPressed: () => showConversationContextMenu(
            context,
            ref,
            const Offset(20, 20),
            conversation,
            l10n,
          ),
          child: const Text('Open'),
        ),
      ),
    );
  }
}

/// Stands in for a relay that accepts the rename and echoes it back.
final class _ConfirmingChannelRenamer implements HermesChannelRenamer {
  final List<String> confirmed = [];

  @override
  Future<void> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) async => confirmed.add(displayName);
}

final class _FlakyReadCommands implements ConversationCommands {
  int readAttempts = 0;
  final firstRead = Completer<void>();

  @override
  Future<void> markRead(
    int conversationId, {
    required ConversationKind kind,
    DateTime? readThrough,
  }) async {
    readAttempts++;
    if (readAttempts == 1) await firstRead.future;
  }

  @override
  Future<void> delete(int conversationId, {required ConversationKind kind}) =>
      Future<void>.value();

  @override
  Future<void> rename(
    int conversationId,
    String title, {
    required ConversationKind kind,
  }) => Future<void>.value();

  @override
  Future<void> setBookmarked(
    int conversationId, {
    required bool bookmarked,
    required ConversationKind kind,
  }) => Future<void>.value();

  @override
  Future<void> moveToFolder(
    int conversationId, {
    required int? folderId,
    required ConversationKind kind,
  }) => Future<void>.value();
}

final class _BlockingReadCommands implements ConversationCommands {
  _BlockingReadCommands(this.delegate);

  final ConversationCommands delegate;
  final Completer<void> entered = Completer<void>();
  final Completer<void> _release = Completer<void>();

  void release() => _release.complete();

  @override
  Future<void> markRead(
    int conversationId, {
    required ConversationKind kind,
    DateTime? readThrough,
  }) async {
    if (!entered.isCompleted) entered.complete();
    await _release.future;
    await delegate.markRead(
      conversationId,
      kind: kind,
      readThrough: readThrough,
    );
  }

  @override
  Future<void> delete(int conversationId, {required ConversationKind kind}) =>
      delegate.delete(conversationId, kind: kind);

  @override
  Future<void> rename(
    int conversationId,
    String title, {
    required ConversationKind kind,
  }) => delegate.rename(conversationId, title, kind: kind);

  @override
  Future<void> setBookmarked(
    int conversationId, {
    required bool bookmarked,
    required ConversationKind kind,
  }) => delegate.setBookmarked(
    conversationId,
    bookmarked: bookmarked,
    kind: kind,
  );

  @override
  Future<void> moveToFolder(
    int conversationId, {
    required int? folderId,
    required ConversationKind kind,
  }) => delegate.moveToFolder(conversationId, folderId: folderId, kind: kind);
}

final class _PresentationVoiceRecorder implements HermesVoiceRecorderPort {
  @override
  void cancel() {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected recorder call');
}
