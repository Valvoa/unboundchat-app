// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../services/api/codex_auth_service.dart';
import '../../../../services/api/codex_service.dart';
import '../../../../services/storage/secure_storage_provider.dart';
import '../../../models/data/repositories/model_repository.dart';

/// Only the public code and browser destination cross into presentation.
class ChatGptLoginChallenge {
  const ChatGptLoginChallenge({
    required this.userCode,
    required this.verificationUri,
  });

  final String userCode;
  final Uri verificationUri;
}

final chatGptSubscriptionControllerProvider =
    Provider<ChatGptSubscriptionController>((ref) {
      final controller = ChatGptSubscriptionController(ref);
      ref.onDispose(controller.cancelLogin);
      return controller;
    });

final chatGptConnectionProvider = FutureProvider<bool>(
  (ref) async => (await ref.watch(codexAuthProvider).readCredentials()) != null,
);

/// Settings facade for the account login lifecycle and model-list refresh.
class ChatGptSubscriptionController {
  ChatGptSubscriptionController(this._ref);

  final Ref _ref;
  CodexDeviceChallenge? _challenge;
  CancelToken? _cancellation;
  int _loginGeneration = 0;

  Future<bool> isConnected() async =>
      (await _ref.read(codexAuthProvider).readCredentials()) != null;

  Future<ChatGptLoginChallenge> beginLogin() async {
    cancelLogin();
    final generation = _loginGeneration;
    final challenge = await _ref.read(codexAuthProvider).beginLogin();
    if (generation != _loginGeneration) {
      throw StateError('ChatGPT sign-in was cancelled.');
    }
    _challenge = challenge;
    _cancellation = CancelToken();
    return ChatGptLoginChallenge(
      userCode: challenge.userCode,
      verificationUri: challenge.verificationUri,
    );
  }

  Future<void> finishLogin() async {
    final challenge = _challenge;
    final cancellation = _cancellation;
    if (challenge == null || cancellation == null) {
      throw StateError('ChatGPT sign-in was cancelled.');
    }
    await _ref
        .read(codexAuthProvider)
        .finishLogin(challenge, cancelToken: cancellation);
    if (cancellation.isCancelled) return;
    _challenge = null;
    _cancellation = null;
    await _refreshModels();
  }

  void cancelLogin() {
    _loginGeneration++;
    _cancellation?.cancel();
    _cancellation = null;
    _challenge = null;
  }

  Future<void> signOut() async {
    cancelLogin();
    await _ref.read(codexAuthProvider).signOut();
    await _refreshModels();
  }

  Future<void> _refreshModels() async {
    _ref.invalidate(chatGptConnectionProvider);
    _ref.invalidate(asyncCodexServiceProvider);
    _ref.invalidate(hasAnyApiKeyProvider);
    await _ref
        .read(modelsNotifierProvider.notifier)
        .fetchModels(forceRefresh: true);
  }
}
