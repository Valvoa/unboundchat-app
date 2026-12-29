// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/subscription/premium_features.dart';
import '../../../../services/subscription/subscription_providers.dart';
import '../../data/repositories/system_prompt_repository.dart';

enum _SystemPromptWriteOperation {
  create,
  update,
  reset,
  delete,
  setDefault,
  clearDefault,
}

/// Provider for all system prompts (reactive stream)
final systemPromptsProvider = StreamProvider.autoDispose<List<SystemPrompt>>((
  ref,
) {
  final repository = ref.watch(systemPromptRepositoryProvider);
  return repository.watchAllPrompts();
});

/// Provider for getting a specific prompt by ID
final systemPromptByIdProvider = FutureProvider.family<SystemPrompt?, int>((
  ref,
  id,
) async {
  final repository = ref.watch(systemPromptRepositoryProvider);
  // Sync imports bypass the notifier, so database emissions own cache freshness.
  await ref.watch(systemPromptsProvider.selectAsync((prompts) => prompts));
  return repository.getPromptById(id);
});

/// Provider for the default system prompt
final defaultSystemPromptProvider = FutureProvider<SystemPrompt?>((ref) async {
  final repository = ref.watch(systemPromptRepositoryProvider);
  await ref.watch(systemPromptsProvider.selectAsync((prompts) => prompts));
  return repository.getDefaultPrompt();
});

/// State notifier for managing system prompt operations
class SystemPromptNotifier extends AsyncNotifier<void> {
  late SystemPromptRepository _repository;

  @override
  void build() {
    _repository = ref.watch(systemPromptRepositoryProvider);
  }

  bool get _canEditCustomPrompts =>
      ref.read(featureUnlockedProvider(PremiumFeature.customSystemPrompts));

  Future<bool> _isCustomPrompt(int id) async {
    final prompt = await _repository.getPromptById(id);
    return prompt != null && !prompt.isBuiltIn;
  }

  /// Create a new custom prompt
  Future<SystemPrompt?> createPrompt({
    required String name,
    required String content,
    String? icon,
    bool isDefault = false,
    String? defaultModelKey,
  }) async {
    state = const AsyncValue.loading();
    try {
      if (!_canEditCustomPrompts) {
        throw StateError('Custom system prompts require Pro');
      }
      final prompt = await _repository.createPrompt(
        name: name,
        content: content,
        icon: icon,
        isDefault: isDefault,
        defaultModelKey: defaultModelKey,
      );
      state = const AsyncValue.data(null);
      ref.invalidate(systemPromptsProvider);
      return prompt;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.settingsSystemPromptWriteFailed,
        fields: {
          'operation': LogValue.name(_SystemPromptWriteOperation.create),
        },
        error: e,
        stackTrace: st,
      );
      state = AsyncValue.error(e, st);
      return null;
    }
  }

  /// Update an existing prompt
  Future<SystemPrompt?> updatePrompt({
    required int id,
    String? name,
    String? content,
    String? icon,
    bool? isDefault,
    String? defaultModelKey,
    bool clearDefaultModelKey = false,
  }) async {
    state = const AsyncValue.loading();
    try {
      if (await _isCustomPrompt(id) && !_canEditCustomPrompts) {
        throw StateError('Custom system prompts are read-only without Pro');
      }
      final prompt = await _repository.updatePrompt(
        id: id,
        name: name,
        content: content,
        icon: icon,
        isDefault: isDefault,
        defaultModelKey: defaultModelKey,
        clearDefaultModelKey: clearDefaultModelKey,
      );
      state = const AsyncValue.data(null);
      ref.invalidate(systemPromptsProvider);
      ref.invalidate(systemPromptByIdProvider(prompt.id));
      ref.invalidate(defaultSystemPromptProvider);
      return prompt;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.settingsSystemPromptWriteFailed,
        fields: {
          'operation': LogValue.name(_SystemPromptWriteOperation.update),
          'promptRef': LogValue.ref(LogRef.rowId(id)),
        },
        error: e,
        stackTrace: st,
      );
      state = AsyncValue.error(e, st);
      return null;
    }
  }

  /// Reset a built-in prompt to its canonical default
  Future<SystemPrompt?> resetBuiltInPrompt(int id) async {
    state = const AsyncValue.loading();
    try {
      final prompt = await _repository.resetBuiltInPrompt(id);
      state = const AsyncValue.data(null);
      ref.invalidate(systemPromptsProvider);
      ref.invalidate(systemPromptByIdProvider(id));
      ref.invalidate(defaultSystemPromptProvider);
      return prompt;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.settingsSystemPromptWriteFailed,
        fields: {
          'operation': LogValue.name(_SystemPromptWriteOperation.reset),
          'promptRef': LogValue.ref(LogRef.rowId(id)),
        },
        error: e,
        stackTrace: st,
      );
      state = AsyncValue.error(e, st);
      return null;
    }
  }

  /// Delete a custom prompt
  Future<bool> deletePrompt(int id) async {
    state = const AsyncValue.loading();
    try {
      if (await _isCustomPrompt(id) && !_canEditCustomPrompts) {
        throw StateError('Custom system prompts are read-only without Pro');
      }
      final result = await _repository.deletePrompt(id);
      state = const AsyncValue.data(null);
      ref.invalidate(systemPromptsProvider);
      ref.invalidate(systemPromptByIdProvider(id));
      ref.invalidate(defaultSystemPromptProvider);
      return result;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.settingsSystemPromptWriteFailed,
        fields: {
          'operation': LogValue.name(_SystemPromptWriteOperation.delete),
          'promptRef': LogValue.ref(LogRef.rowId(id)),
        },
        error: e,
        stackTrace: st,
      );
      state = AsyncValue.error(e, st);
      return false;
    }
  }

  /// Set a prompt as the default
  Future<bool> setDefaultPrompt(int id) async {
    state = const AsyncValue.loading();
    final stopwatch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiSystemPromptEditObserved,
      fields: {'phase': LogValue.token('default_write_started')},
    );
    try {
      await _repository.setDefaultPrompt(id);
      state = const AsyncValue.data(null);
      ref.invalidate(systemPromptsProvider);
      ref.invalidate(defaultSystemPromptProvider);
      AppLogger.instance.event(
        LogEvents.uiSystemPromptEditOk,
        fields: {
          'phase': LogValue.token('default_write_ok'),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return true;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.settingsSystemPromptWriteFailed,
        fields: {
          'operation': LogValue.name(_SystemPromptWriteOperation.setDefault),
          'errorRuntimeType': LogValue.errorType(e),
          'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidState),
          'promptRef': LogValue.ref(LogRef.rowId(id)),
        },
        error: e,
        stackTrace: st,
      );
      state = AsyncValue.error(e, st);
      return false;
    }
  }

  /// Clear the default prompt (set to "None")
  Future<bool> clearDefault() async {
    state = const AsyncValue.loading();
    final stopwatch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiSystemPromptEditObserved,
      fields: {'phase': LogValue.token('default_write_started')},
    );
    try {
      await _repository.clearDefaultPrompt();
      state = const AsyncValue.data(null);
      ref.invalidate(systemPromptsProvider);
      ref.invalidate(defaultSystemPromptProvider);
      AppLogger.instance.event(
        LogEvents.uiSystemPromptEditOk,
        fields: {
          'phase': LogValue.token('default_write_ok'),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return true;
    } catch (e, st) {
      AppLogger.instance.event(
        LogEvents.settingsSystemPromptWriteFailed,
        fields: {
          'operation': LogValue.name(_SystemPromptWriteOperation.clearDefault),
          'errorRuntimeType': LogValue.errorType(e),
          'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidState),
        },
        error: e,
        stackTrace: st,
      );
      state = AsyncValue.error(e, st);
      return false;
    }
  }
}

final systemPromptNotifierProvider =
    AsyncNotifierProvider<SystemPromptNotifier, void>(SystemPromptNotifier.new);
