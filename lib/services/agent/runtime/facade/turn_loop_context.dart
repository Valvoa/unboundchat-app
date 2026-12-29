// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../../../api/openrouter/openrouter_client.dart';
import '../../../api/streaming_chunk.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../../privacy/ai_transfer_consent_scope.dart';
import '../compression/context_compressor.dart';
import '../compression/token_estimator.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/model_call.dart';
import '../contracts/session_store.dart';
import '../contracts/turn_types.dart';
import '../identity/runtime_context_file_reader.dart';
import '../loop/turn_loop.dart';
import '../provider/runtime_privacy_admission.dart';
import '../provider/model_attempt_trace.dart';
import '../session/session_wire_serializer.dart';

/// Gives the loop the frozen system prompt and durable compression storage.
class FacadeTurnLoopContext implements TurnLoopContext {
  FacadeTurnLoopContext({
    required this.store,
    required this.files,
    required this.compressor,
    required this.models,
    required this.gateway,
  });
  final SessionStore store;
  final WorkspaceFileStore files;
  final ContextCompressor compressor;
  final AgentModelResolver models;
  final RuntimeCapabilityGateway gateway;

  @override
  Future<List<ChatMessage>> serialize(
    TurnRequest request,
    List<SessionMessage> active,
    UnifiedModel model,
  ) async {
    void current() => request.scope.token.requirePrivacyCurrent();
    current();
    final result =
        await SessionWireSerializer(
          media: _WorkspaceMedia(files, request.scope.workspace, current),
          attachments: _WorkspaceAttachmentText(
            files,
            request.scope.workspace,
            current,
          ),
        ).toChatMessages(
          systemPrompt: request.prompt.systemPrompt,
          active: active,
          ephemeralPrefix: request.ephemeralPrefix,
          model: model,
          attachmentsAsText:
              request.scope.surface.tools.isEmpty ||
              !models.profileFor(model).supportsTools,
          supportsTools: models.profileFor(model).supportsTools,
        );
    current();
    return result;
  }

  @override
  Future<bool> maybeCompress(
    TurnRequest request, {
    required bool forced,
    required UnifiedModel model,
  }) async {
    void requireCurrent() => request.scope.token.requirePrivacyCurrent();
    requireCurrent();
    final session = await _read(
      store.getSession(request.scope.session.id),
      request,
    );
    if (session == null) throw const SessionPersistenceException('session');
    final active = await _read(store.activeMessages(session.id), request);
    final profile = models.profileFor(model);
    final result = await compressor.compressTraced(
      trace: request.scope.trace,
      store: store,
      session: session,
      active: active,
      contextLength: profile.contextLength,
      maxOutputTokens: profile.maxOutputTokens,
      modelKey: model.uniqueKey,
      fixedTokens:
          ((request.prompt.systemPrompt.length +
                      jsonEncode(
                        profile.supportsTools
                            ? request.prompt.toolSchemas
                            : const [],
                      ).length) /
                  4)
              .ceil() +
          const TokenEstimator().messages(request.ephemeralPrefix),
      requireCurrent: requireCurrent,
      force: forced,
      summarizer:
          ({
            required instructions,
            required transcript,
            required maxOutputTokens,
          }) async {
            final service = await _read(models.serviceFor(model), request);
            if (service == null) return null;
            requireCurrent();
            requireRuntimePrivacyRecipient(request.scope.token, model, service);
            final admission = await gateway.admitPaidModelCall(
              request.scope,
              model,
            );
            final text = StringBuffer();
            TokenUsage? usage;
            String? generationId;
            Object? failure;
            final cancelToken = CancelToken();
            unawaited(
              request.scope.token.cancelled.then((_) {
                cancelToken.cancel();
              }),
            );
            final summaryMessages = [
              ChatMessage(role: 'system', content: instructions),
              ChatMessage(role: 'user', content: transcript),
            ];
            try {
              requireCurrent();
              await for (final chunk in tracedModelAttemptStream(
                source: () => service.streamMessage(
                  modelId: model.id,
                  transferPurpose: AiTransferPurpose.agent,
                  messages: summaryMessages,
                  maxTokens: maxOutputTokens,
                  transferOperation: request.scope.token.transferOperation,
                  zdrEnabled: request.scope.token.zdrEnabled,
                  requestIsCurrent: () => request.scope.token.requestIsCurrent,
                  cancelToken: cancelToken,
                ),
                trace: request.scope.trace,
                model: model.id,
                provider: model.provider.name,
                messages: summaryMessages,
                purpose: 'compaction',
                cancelToken: cancelToken,
                cancelled: request.scope.token.cancelled,
              )) {
                requireCurrent();
                if (chunk.content != null) text.write(chunk.content);
                usage = chunk.usage ?? usage;
                generationId = chunk.generationId ?? generationId;
              }
              requireCurrent();
            } catch (error) {
              failure = error;
              rethrow;
            } finally {
              await gateway.recordModelCallUsage(
                request.scope,
                model: model,
                generationId: generationId,
                usage: usage,
                admission: admission,
                failure: failure,
              );
            }
            requireCurrent();
            return text.isEmpty ? null : text.toString();
          },
    );
    return result.applied;
  }

  Future<T> _read<T>(Future<T> future, TurnRequest request) async {
    request.scope.token.throwIfCancelled();
    final value = await Future.any<T>([
      future,
      request.scope.token.cancelled.then((_) {
        request.scope.token.throwIfCancelled();
        throw StateError('Cancellation signal did not cancel its owner');
      }),
    ]);
    request.scope.token.throwIfCancelled();
    return value;
  }
}

class _WorkspaceMedia implements SessionMediaResolver {
  const _WorkspaceMedia(this.files, this.scope, this.checkCurrent);
  final WorkspaceFileStore files;
  final WorkspaceScopeBinding scope;
  final void Function() checkCurrent;
  @override
  Future<ImageAttachment?> image(SessionImagePart part) async {
    checkCurrent();
    final revision = part.file.revision;
    if (revision == null || revision < 1) return null;
    final reader = files;
    if (reader is! WorkspaceSnapshotReader) {
      throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
    }
    try {
      final snapshot = await (reader as WorkspaceSnapshotReader)
          .readByteSnapshot(
            scope,
            part.file.path,
            expectedFileUuid: part.file.fileUuid,
            expectedRevision: revision,
            checkCurrent: checkCurrent,
          );
      checkCurrent();
      return ImageAttachment(
        base64Data: base64Encode(snapshot.bytes),
        mimeType: part.mimeType,
      );
    } on WorkspaceException catch (error) {
      if (error.errorCode == AppErrorCode.workspaceNotFound ||
          error.errorCode == AppErrorCode.workspaceRevisionConflict) {
        return null;
      }
      rethrow;
    }
  }
}

class _WorkspaceAttachmentText implements SessionAttachmentTextResolver {
  const _WorkspaceAttachmentText(this.files, this.scope, this.checkCurrent);
  final WorkspaceFileStore files;
  final WorkspaceScopeBinding scope;
  final void Function() checkCurrent;
  @override
  Future<SessionAttachmentText?> text(SessionAttachmentPart part) async {
    checkCurrent();
    final revision = part.file.revision;
    if (revision == null || revision < 1) return null;
    try {
      final source = await readRuntimeWorkspaceText(
        files,
        scope,
        part.file.path,
        expectedFileUuid: part.file.fileUuid,
        expectedRevision: revision,
        checkCurrent: checkCurrent,
      );
      checkCurrent();
      return SessionAttachmentText(
        text: source.prefix(30000),
        totalLength: source.text.length,
        // A legacy preview is not the bytes the note describes.
        note: source.derivation == WorkspaceTextDerivation.actualBytes
            ? source.snapshot.extractionNote
            : null,
      );
    } on WorkspaceException catch (error) {
      if (error.errorCode == AppErrorCode.workspaceNotFound ||
          error.errorCode == AppErrorCode.workspaceRevisionConflict) {
        return null;
      }
      // History rows are serialized again on every request, so an unreadable
      // document would otherwise fail every later turn in the chat.
      if (error.errorCode == AppErrorCode.workspaceBinaryFile ||
          error.errorCode == AppErrorCode.workspaceTooLarge) {
        AppLogger.instance.event(
          LogEvents.agentRuntimeSerializationDegraded,
          fields: {
            'repair': LogValue.token('attachment_unreadable'),
            'errorCode': LogValue.errorCode(error.errorCode),
          },
        );
        return const SessionAttachmentText.unreadable();
      }
      rethrow;
    }
  }
}
