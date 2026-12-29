// SPDX-License-Identifier: MIT
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';

import 'mock_services.dart';

/// Simulates a successful streaming response by:
/// 1. Creating an assistant message in the DB
/// 2. Writing the final content to the message
/// 3. Returning a completed StreamingSession
///
/// Use this to stub [MockChatStreamingService.startStreaming]
/// for tests that need to verify chat send/receive flow.
Future<void> setupFakeStreamingResponse(
  MockChatStreamingService mockStreaming,
  MessageRepository messageRepo, {
  String responseContent = 'Hello! How can I help you?',
  bool shouldFail = false,
  String errorMessage = 'Network error',
}) async {
  when(
    () => mockStreaming.startStreaming(
      conversationId: any(named: 'conversationId'),
      assistantMessageId: any(named: 'assistantMessageId'),
      model: any(named: 'model'),
      messages: any(named: 'messages'),
      userMessage: any(named: 'userMessage'),
      capturedIdentity: any(named: 'capturedIdentity'),
      settings: any(named: 'settings'),
      webSearchEnabled: any(named: 'webSearchEnabled'),
      tools: any(named: 'tools'),
      maxToolIterations: any(named: 'maxToolIterations'),
      admissionReservation: any(named: 'admissionReservation'),
      onStreamStarted: any(named: 'onStreamStarted'),
    ),
  ).thenAnswer((invocation) async {
    final conversationId = invocation.namedArguments[#conversationId] as int;
    final assistantMessageId =
        invocation.namedArguments[#assistantMessageId] as int;
    final model = invocation.namedArguments[#model] as UnifiedModel;
    final capturedIdentity =
        invocation.namedArguments[#capturedIdentity] as LocalDataIdentity?;
    final webSearchEnabled =
        invocation.namedArguments[#webSearchEnabled] as bool;
    final maxToolIterations =
        invocation.namedArguments[#maxToolIterations] as int;
    final admissionReservation =
        invocation.namedArguments[#admissionReservation]
            as GenerationAdmissionReservation?;

    if (shouldFail) {
      // Update the existing assistant message to error state
      await messageRepo.updateStatus(assistantMessageId, MessageStatus.failed);
      await messageRepo.updateContent(assistantMessageId, errorMessage);
      return null;
    }

    final onStreamStarted =
        invocation.namedArguments[#onStreamStarted] as Future<void> Function()?;
    final session = StreamingSession(
      conversationId: conversationId,
      assistantMessageId: assistantMessageId,
      model: model,
      localDataIdentity: capturedIdentity ?? const LocalDataIdentity.guest(),
      webSearchEnabled: webSearchEnabled,
      maxToolIterations: maxToolIterations,
      admissionReservation: admissionReservation,
    );
    await onStreamStarted?.call();

    // Update the existing assistant message with response content
    await messageRepo.updateContent(assistantMessageId, responseContent);
    await messageRepo.updateStatus(assistantMessageId, MessageStatus.sent);

    session.content = responseContent;
    session.isComplete = true;

    return session;
  });
}

/// Stubs [MockChatStreamingService.startStreaming] to simulate
/// a cancelled response (returns null).
void setupFakeCancelledStream(MockChatStreamingService mockStreaming) {
  when(
    () => mockStreaming.startStreaming(
      conversationId: any(named: 'conversationId'),
      assistantMessageId: any(named: 'assistantMessageId'),
      model: any(named: 'model'),
      messages: any(named: 'messages'),
      userMessage: any(named: 'userMessage'),
      capturedIdentity: any(named: 'capturedIdentity'),
      settings: any(named: 'settings'),
      webSearchEnabled: any(named: 'webSearchEnabled'),
      tools: any(named: 'tools'),
      maxToolIterations: any(named: 'maxToolIterations'),
      admissionReservation: any(named: 'admissionReservation'),
      onStreamStarted: any(named: 'onStreamStarted'),
    ),
  ).thenAnswer((_) async => null);
}
