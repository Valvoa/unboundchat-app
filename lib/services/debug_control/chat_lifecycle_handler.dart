// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/utils/log_ref.dart';
import '../../features/chat/presentation/providers/chat_providers.dart';
import '../../features/models/data/repositories/model_repository.dart';
import '../../features/settings/data/repositories/system_prompt_repository.dart';
import '../chat/chat_streaming_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Drives chat-related lifecycle operations from the agent harness:
/// active model switching, programmatic system prompt creation, and stream
/// cancellation.
///
/// These wrap existing user-facing flows (the same ones the model picker,
/// system prompt editor, and chat UI hit) so the harness exercises the
/// production code path rather than poking at lower-level services in
/// ways that drift from how real users trigger them.
class ChatLifecycleHandler {
  ChatLifecycleHandler({required this.container});
  final ProviderContainer container;

  /// Canonical [ApiProviderType.name] keyed by lowercase short names the
  /// agent is likely to guess. The model resolver compares
  /// [UnifiedModel.uniqueKey] (`'<enumName>:<id>'`) exactly, so a
  /// lowercase-flat guess like `'openrouter'` would silently miss every
  /// candidate. Normalizing here means the agent's intent ("the
  /// OpenRouter `gpt-5-nano` model") survives the case-sensitive match.
  static const _providerCanonical = {
    'openrouter': 'openRouter',
    'openai': 'openAi',
    'google': 'google',
    'gemini': 'google',
    'selfhosted': 'selfHosted',
    'self-hosted': 'selfHosted',
    'self_hosted': 'selfHosted',
  };

  String _normalizeProvider(String raw) =>
      _providerCanonical[raw.toLowerCase()] ?? raw;

  /// Set the active model for an existing conversation. Mirrors what the
  /// model picker does when the user switches mid-conversation: drives the
  /// in-memory `selectedModelKeyProvider` (the StateProvider the chat
  /// screen actually reads in its send path), persists to the
  /// last-used-model store, and writes the conversation row.
  ///
  /// All three steps matter: the chat screen's send path re-applies the
  /// provider value on every send via `updateLastModel`, so just writing
  /// the DB without driving the provider gets silently overwritten. The
  /// `lastUsedModel` write covers cold-boot scenarios where the picker
  /// re-initializes from prefs.
  Future<Map<String, dynamic>> setActiveModel({
    required int conversationId,
    required String modelId,
    required String providerId,
  }) async {
    final canonicalProvider = _normalizeProvider(providerId);
    final modelKey = '$canonicalProvider:$modelId';
    if (canonicalProvider != providerId) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessTrace,
        fields: {
          'operation': LogValue.token('active_model_set'),
          'phase': LogValue.token('provider_normalized'),
          'providerBefore': LogValue.token(providerId),
          'providerAfter': LogValue.token(canonicalProvider),
        },
      );
    }
    // Block until cold-start load of lastUsedModelProvider has finished —
    // its constructor kicks off an async prefs read that will overwrite
    // whatever we set below if it lands later.
    await container.read(lastUsedModelProvider.notifier).waitForLoad();
    container.read(selectedModelKeyProvider.notifier).state = modelKey;
    await container
        .read(lastUsedModelProvider.notifier)
        .setLastUsedModel(modelKey);
    final repo = container.read(conversationRepositoryProvider);
    await repo.updateLastModel(conversationId, modelId, canonicalProvider);
    AppLogger.instance.event(
      LogEvents.toolsHarnessOk,
      fields: {
        'operation': LogValue.token('active_model_set'),
        'conversationRef': LogValue.ref(LogRef.rowId(conversationId)),
        'modelId': LogValue.token(modelId),
        'provider': LogValue.token(canonicalProvider),
      },
    );
    return {
      'ok': true,
      'conversationId': conversationId,
      'modelId': modelId,
      'providerId': canonicalProvider,
      'modelKey': modelKey,
    };
  }

  /// Set the active model when no conversation row exists yet (fresh app,
  /// first send). The chat screen creates the conversation lazily on first
  /// send, so the harness can't pass a `conversationId` for that case.
  /// Drives the same providers as `setActiveModel`, just without the DB
  /// write.
  Future<Map<String, dynamic>> setActiveModelByKey({
    required String modelKey,
  }) async {
    // Normalize the provider segment of the key (`'<provider>:<id>'`) so a
    // lowercase guess like `'openrouter:openai/gpt-5-nano'` resolves to the
    // canonical `'openRouter:openai/gpt-5-nano'` the resolver compares
    // against. Only the segment before the first colon is touched — model
    // ids after the colon are server-defined and stay exact.
    final colonIdx = modelKey.indexOf(':');
    String canonicalKey = modelKey;
    if (colonIdx > 0) {
      final providerPart = modelKey.substring(0, colonIdx);
      final tail = modelKey.substring(colonIdx + 1);
      final canonicalProvider = _normalizeProvider(providerPart);
      if (canonicalProvider != providerPart) {
        canonicalKey = '$canonicalProvider:$tail';
        AppLogger.instance.event(
          LogEvents.toolsHarnessTrace,
          fields: {
            'operation': LogValue.token('active_model_set'),
            'phase': LogValue.token('model_key_normalized'),
            'modelKeyBefore': LogValue.token(modelKey),
            'modelKeyAfter': LogValue.token(canonicalKey),
          },
        );
      }
    }
    // Block until cold-start load of lastUsedModelProvider has finished —
    // its constructor kicks off an async prefs read that will overwrite
    // whatever we set below if it lands later.
    await container.read(lastUsedModelProvider.notifier).waitForLoad();
    container.read(selectedModelKeyProvider.notifier).state = canonicalKey;
    await container
        .read(lastUsedModelProvider.notifier)
        .setLastUsedModel(canonicalKey);
    AppLogger.instance.event(
      LogEvents.toolsHarnessOk,
      fields: {
        'operation': LogValue.token('active_model_set'),
        'phase': LogValue.token('without_conversation'),
        'modelId': LogValue.token(canonicalKey),
      },
    );
    return {
      'ok': true,
      'modelKey': canonicalKey,
      if (canonicalKey != modelKey) 'normalizedFrom': modelKey,
    };
  }

  /// Programmatically create a system prompt with the given content.
  Future<Map<String, dynamic>> createSystemPrompt({
    required String name,
    required String content,
    String? icon,
  }) async {
    if (name.isEmpty) throw 'createSystemPrompt.name required';
    if (content.isEmpty) throw 'createSystemPrompt.content required';
    final repo = container.read(systemPromptRepositoryProvider);
    final created = await repo.createPrompt(
      name: name,
      content: content,
      icon: icon,
    );
    AppLogger.instance.event(
      LogEvents.toolsHarnessOk,
      fields: {
        'operation': LogValue.token('system_prompt_create'),
        'promptRef': LogValue.ref(LogRef.rowId(created.id)),
      },
    );
    return {'ok': true, 'id': created.id, 'name': created.name};
  }

  /// Cancel an active streaming session. Returns whether a session was
  /// actually cancelled (false if there was none in flight, which the
  /// agent treats as a no-op rather than an error — useful for the
  /// "send and cancel before assistant starts" stress case).
  Future<Map<String, dynamic>> cancelStream({
    required int conversationId,
  }) async {
    final svc = container.read(chatStreamingServiceProvider);
    final hadActive = svc.hasActiveSession(conversationId);
    if (!hadActive) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessTrace,
        fields: {
          'operation': LogValue.token('stream_cancel'),
          'conversationRef': LogValue.ref(LogRef.rowId(conversationId)),
          'phase': LogValue.token('no_active_session'),
        },
      );
      return {'ok': true, 'cancelled': false, 'reason': 'no_active_session'};
    }
    await svc.cancelSession(conversationId);
    AppLogger.instance.event(
      LogEvents.toolsHarnessOk,
      fields: {
        'operation': LogValue.token('stream_cancel'),
        'conversationRef': LogValue.ref(LogRef.rowId(conversationId)),
        'phase': LogValue.token('cancelled'),
      },
    );
    return {'ok': true, 'cancelled': true};
  }
}
