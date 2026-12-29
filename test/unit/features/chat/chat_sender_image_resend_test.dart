// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' as tables;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/chat/data/repositories/attachment_repository.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_sender.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

import '../../../helpers/fake_agent_runtime_facade.dart';
import '../../../helpers/silent_error_log_capture.dart';
import '../../../helpers/test_app.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_provider_overrides.dart';

const _model = UnifiedModel(
  id: 'test/image-generation',
  name: 'Image test',
  provider: ApiProviderType.openRouter,
  supportsVision: true,
  supportsImageGeneration: true,
);

class _Scroll extends Mock implements ChatScrollController {}

class _Lifecycle extends Mock implements AppLifecycleService {}

class _Files extends Mock implements FilePickerService {}

class _Budget extends BudgetNotifier {
  @override
  BudgetSettings build() => BudgetSettings.defaults;
  @override
  Future<bool> shouldBlockSending() async => false;
  @override
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async => GenerationAdmissionReservation(
    identity: identity,
    reservationId: 'image-resend',
    release: () {},
  );
}

class _Streaming extends ChatStreamingService {
  _Streaming(super.ref);
  final requests = <List<ChatMessage>>[];
  Future<void> Function()? beforeAccept;
  bool refuse = false;

  @override
  Future<StreamingSession?> startStreaming({
    required int conversationId,
    required int? assistantMessageId,
    required UnifiedModel model,
    required List<ChatMessage> messages,
    required String userMessage,
    LocalDataIdentity? capturedIdentity,
    AiTransferConsentOperation? transferOperation,
    ModelSettings? settings,
    bool webSearchEnabled = false,
    List<Map<String, dynamic>>? tools,
    int maxToolIterations = 5,
    GenerationAdmissionReservation? admissionReservation,
    Future<Message?> Function()? createAssistantMessage,
    Future<void> Function()? onStreamStarted,
  }) async {
    requests.add(messages);
    admissionReservation?.release();
    await beforeAccept?.call();
    if (refuse) return null;
    await onStreamStarted?.call();
    return StreamingSession(
        conversationId: conversationId,
        assistantMessageId: assistantMessageId!,
        model: model,
        localDataIdentity: capturedIdentity ?? const LocalDataIdentity.guest(),
      )
      ..isComplete = true
      ..updateStatus(StreamingStatus.completed);
  }
}

void main() {
  for (final scenario in ['edit', 'regenerate', 'missing', 'refused']) {
    testWidgets('image resend retains attachments: $scenario', (tester) async {
      await initTestPreferences();
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final parent = Directory('build/image-resend')
        ..createSync(recursive: true);
      final root = parent.createTempSync('case-');
      addTearDown(() => root.delete(recursive: true));
      final reference = File('${root.path}/reference.png')
        ..writeAsBytesSync([1, 2, 3, 4]);
      final setup = createTestOverrides(models: [_model]);
      addTearDown(setup.db.close);
      final conversation = await insertTestConversation(setup.db);
      final user = await insertTestMessage(
        setup.db,
        conversationId: conversation.id,
        content: 'original prompt',
      );
      final answer = await insertTestMessage(
        setup.db,
        conversationId: conversation.id,
        role: tables.MessageRole.assistant,
        content: 'original answer',
      );
      final facade = FakeAgentRuntimeFacade()
        ..route = RuntimeRoute.imageGenerationLegacy;
      addTearDown(facade.dispose);
      late ChatSender sender;
      late ProviderContainer container;
      late _Streaming streaming;
      final feedback = <String>[];
      ChatHistoryAttachmentException? recovery;
      Future<bool> Function(Set<int>)? retry;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ...setup.overrides.where(
              (o) =>
                  o.origin != selectedModelProvider &&
                  o.origin != chatStreamingServiceProvider,
            ),
            selectedModelProvider.overrideWithValue(_model),
            budgetProvider.overrideWith(_Budget.new),
            agentRuntimeFacadeProvider.overrideWithValue(facade),
            chatStreamingServiceProvider.overrideWith((ref) {
              streaming = _Streaming(ref)..refuse = scenario == 'refused';
              ref.onDispose(streaming.dispose);
              return streaming;
            }),
          ],
          child: Consumer(
            builder: (context, ref, _) {
              container = ProviderScope.containerOf(context, listen: false);
              sender = ChatSender(
                ref: ref,
                container: container,
                scroll: _Scroll(),
                lifecycle: _Lifecycle(),
                filePicker: _Files(),
                getConversationId: () => conversation.id,
                setConversationId: (_) {},
                notifyConversationCreated: (_) {},
                attachStreamingObservers: () {},
                isMounted: () => true,
                onHistoryAttachmentFailure: (error, resend) {
                  recovery = error;
                  retry = resend;
                },
                showSnackBar:
                    ({
                      required String message,
                      SnackBarKind kind = SnackBarKind.neutral,
                      String? actionLabel,
                      VoidCallback? onAction,
                    }) => feedback.add(message),
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final attachment = await tester.runAsync(
        () => container
            .read(attachmentRepositoryProvider)
            .createAttachment(
              messageId: user.id,
              filePath: reference.path,
              fileName: 'reference.png',
              type: tables.AttachmentType.image,
              fileSize: 4,
              mimeType: 'image/png',
            ),
      );
      if (scenario == 'missing') reference.deleteSync();
      container.read(chatStreamingServiceProvider);
      streaming.beforeAccept = () async {
        final retained = await (setup.db.select(
          setup.db.messages,
        )..where((t) => t.id.equals(answer.id))).getSingle();
        expect(retained.isDeleted, isFalse);
      };
      final content = scenario == 'regenerate' ? user.content : 'edited prompt';
      // Deliberately stale editor input: the persisted row is authoritative.
      final accepted = await tester.runAsync(
        () => sender.sendText(
          AppLocalizationsEn(),
          content,
          const [],
          resendUserMessageId: user.id,
        ),
      );
      await tester.pump();
      Future<Message?> answerRow() => (setup.db.select(
        setup.db.messages,
      )..where((t) => t.id.equals(answer.id))).getSingleOrNull();
      if (scenario == 'missing') {
        expect(accepted, isFalse);
        expect(recovery?.attachmentIds, [attachment!.id]);
        expect(retry, isNotNull);
        expect((await tester.runAsync(answerRow))!.isDeleted, isFalse);
        expect(
          logs.lines,
          contains(
            allOf(
              contains('event=chat.message_history_rebuild.degraded'),
              contains('errorCode='),
              contains('errorRuntimeType='),
            ),
          ),
        );
        final omitted = await tester.runAsync(() => retry!({attachment.id}));
        expect(omitted, isTrue);
        expect(streaming.requests.single.single.images, isEmpty);
      } else {
        expect(accepted, scenario != 'refused');
        expect(streaming.requests, hasLength(1));
        final request = streaming.requests.single.single;
        expect(request.content, content);
        expect(request.images, hasLength(1));
        expect(request.images.single.base64Data, base64Encode([1, 2, 3, 4]));
        expect(request.images.single.mimeType, 'image/png');
      }
      expect(
        (await tester.runAsync(answerRow))?.isDeleted ?? true,
        scenario != 'refused',
      );
      final retained = await tester.runAsync(
        () => container
            .read(attachmentRepositoryProvider)
            .getAttachmentsForMessage(user.id),
      );
      expect(retained!.single.id, attachment!.id);
      expect(retained.single.filePath, reference.path);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
