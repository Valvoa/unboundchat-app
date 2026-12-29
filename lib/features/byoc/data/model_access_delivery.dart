// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../core/utils/log_ref.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../e2e/data/agent_credentials_provider.dart';
import '../domain/model_access_choice.dart';

/// Browser destinations from Hermes v0.22.2, d923a5eb487a17c0a68801bba9ef0f56c81040a8:
/// auth_codex.py:1110, auth_xai.py:195-211 and auth_constants.py:80.
/// MiniMax's returned URLs also appear in test_minimax_oauth.py and
/// test_web_oauth_dispatch.py in that commit. Do not trust a returned host.
bool allowedModelSignInUri(String provider, Uri uri) {
  if (uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      uri.port != 443 ||
      uri.host.isEmpty) {
    return false;
  }
  return switch (provider) {
    'openai-codex' => uri.host == 'auth.openai.com',
    'xai-oauth' => uri.host == 'x.ai' || uri.host.endsWith('.x.ai'),
    'minimax-oauth' => const {
      'minimax.io',
      'portal.minimax.io',
      'api.minimax.io',
    }.contains(uri.host),
    _ => false,
  };
}

/// One credential action, including its uncertain retries and device-code wait.
/// Request IDs survive retries; no code, URI, session or key enters a log.
class ModelAccessDelivery extends ChangeNotifier {
  ModelAccessDelivery({
    required this.client,
    required this.choice,
    required this.readKey,
    required this.onDelivered,
    this.onNewCode,
    this.onOutcome,
    this.onProgress,
    this.onVerifyRequestId,
    this.onLateFailure,
    this.readinessBudget = InteractionBudgets.hermesRead,
    this.pollInterval = const Duration(seconds: 3),
  });
  final HermesAgentCredentialsClient client;
  final ModelAccessChoice choice;
  final Future<String?> Function() readKey;
  final Future<void> Function() onDelivered;
  final Future<void> Function(ModelAccessState state)? onProgress;
  final Future<void> Function(
    ModelAccessState state,
    AgentVerificationState? reason,
  )?
  onOutcome;
  ModelAccessState state = ModelAccessState.idle;
  AgentVerificationState? verificationReason;
  AgentModelVerification? verification;
  final Future<void> Function(String id)? onVerifyRequestId;

  /// A sent command still settles after [cancel]; its owner hears how it failed.
  final void Function(AgentCredentialsException error)? onLateFailure;
  late final _uncertain = <String>{
    if (choice.deliveryState != ModelAccessState.idle) ...[
      choice.requestId,
      choice.defaultRequestId,
      _verifyRequestId,
    ],
  };
  String? _keySnapshot;
  late String _verifyRequestId =
      choice.verifyRequestId ??
      sha256
          .convert(utf8.encode('model_access_verify:${choice.requestId}'))
          .toString()
          .substring(0, 32);
  final _stageWatch = Stopwatch();
  bool get verified => state == ModelAccessState.verified;
  bool get readyWithWarning =>
      state == ModelAccessState.savedUnverified ||
      state == ModelAccessState.savedRestartFailed;

  Future<void> _stage(ModelAccessState next) async {
    if (_stageWatch.isRunning) {
      _log(
        'ok',
        operation: 'model_${state.name}',
        elapsed: _stageWatch.elapsed,
      );
    }
    state = next;
    _stageWatch
      ..reset()
      ..start();
    _log('started', operation: 'model_${next.name}');
    _publish();
    // Persist before admission: a restored owner must reconcile the original
    // receipts even when the process died before receiving a timeout.
    await _persist(() async => onProgress?.call(next));
  }

  final Duration pollInterval;
  final Duration readinessBudget;
  final Future<void> Function(String requestId)? onNewCode;
  AgentOAuthStart? signIn;
  AgentCredentialsFailure? failure;
  bool busy = false;
  bool connected = false;
  bool _disposed = false;
  bool _cancelled = false;
  String? _newCodeRequestId;
  String? _cancelRequestId;
  Future<void>? _work;
  int _generation = 0;
  int? _activeGeneration;
  Completer<void>? _stop;
  Timer? _pollTimer;
  Completer<void>? _pollWake;
  final _storageWork = <Future<void>>{};

  /// The UI result is bounded; native persistence retains its actual lifetime.
  Future<void> get settled async {
    try {
      await _work;
    } finally {
      await storageSettled;
    }
  }

  /// Join native work without replaying a result already reported by _deliver.
  Future<void> get storageSettled => Future.wait(_storageWork.toList());

  Future<void> _persist(Future<void> Function() action) async {
    if (_disposed || _cancelled) {
      throw const AgentCredentialsException(AgentCredentialsFailure.cancelled);
    }
    final work = Future<void>.sync(action);
    _storageWork.add(work);
    try {
      await work;
    } on Object catch (error) {
      // Once the bounded result has returned, it cannot report a late native
      // storage error. This owner still observes and reports its settlement.
      if (_disposed || _cancelled || _activeGeneration == null) {
        _log('failed', operation: 'model_access_storage', error: error);
      }
      rethrow;
    } finally {
      _storageWork.remove(work);
    }
  }

  bool get expired => failure == AgentCredentialsFailure.oauthExpired;
  bool get warning => readyWithWarning;

  void _publish() {
    if (!_disposed) notifyListeners();
  }

  Future<void> deliver({bool newCode = false}) {
    if (_disposed || busy || connected) return settled;
    final retainRequest =
        newCode &&
        const {
          AgentCredentialsFailure.unreachable,
          AgentCredentialsFailure.timedOut,
          AgentCredentialsFailure.outcomeUnknown,
        }.contains(failure);
    if (retainRequest) {
      _log(
        'failed',
        operation: 'model_new_code_retained',
        error: const AgentCredentialsException(
          AgentCredentialsFailure.outcomeUnknown,
        ),
      );
    }
    _cancelled = false;
    busy = true;
    failure = null;
    if (newCode && !retainRequest) {
      _newCodeRequestId = newAgentCredentialsRequestId();
      signIn = null;
      _cancelRequestId = null;
    }
    final generation = ++_generation;
    _activeGeneration = generation;
    final stop = _stop = Completer<void>();
    final work = _work = _deliver(generation, stop);
    _publish();
    return work;
  }

  void _check(int generation) {
    client.requireCurrent();
    if (_cancelled || _disposed || _activeGeneration != generation) {
      throw const AgentCredentialsException(AgentCredentialsFailure.cancelled);
    }
  }

  Future<void> _deliver(int generation, Completer<void> stop) async {
    final watch = Stopwatch()..start();
    var failureReported = false;
    _log('started');
    try {
      final warning = await bounded(
        Future.any([
          _handoff(generation),
          stop.future.then<AgentCredentialsException?>(
            (_) => throw const AgentCredentialsException(
              AgentCredentialsFailure.cancelled,
            ),
          ),
        ]),
        within: InteractionBudgets.modelAccessHandoff,
        onTimeout: LogEvents.apiAgentCredentialsTimedOut,
        reportError: (error, elapsed) {
          _log('failed', error: error, elapsed: elapsed);
          failureReported = true;
        },
      );
      _check(generation);
      failure = warning?.failure;
      connected = true;
      _log(
        warning == null ? 'ok' : 'failed',
        error: warning,
        elapsed: watch.elapsed,
      );
    } on Object catch (error) {
      if (error is! AgentCredentialsException && error is! TimeoutException) {
        if (!failureReported) {
          _log('failed', error: error, elapsed: watch.elapsed);
        }
        rethrow;
      }
      if (_stageWatch.isRunning) {
        _log(
          'failed',
          operation: 'model_${state.name}',
          error: error,
          elapsed: _stageWatch.elapsed,
        );
        _stageWatch.stop();
      }
      state = error is TimeoutException || agentCredentialsOutcomeUnknown(error)
          ? ModelAccessState.unknown
          : state;
      failure = error is TimeoutException
          ? AgentCredentialsFailure.outcomeUnknown
          : (error as AgentCredentialsException).failure;
      if (!failureReported) {
        _log('failed', error: error, elapsed: watch.elapsed);
      }
      if (state == ModelAccessState.unknown && !_disposed && !_cancelled) {
        await _persist(() async => onProgress?.call(state));
      }
    } finally {
      if (_activeGeneration == generation) _activeGeneration = null;
      _wake();
      busy = false;
      _publish();
    }
  }

  Future<AgentCredentialsException?> _handoff(int generation) async {
    AgentCredentialsException? warning;
    try {
      _check(generation);
      if (_newCodeRequestId != null) {
        await _persist(() async => onNewCode?.call(_newCodeRequestId!));
      }
      _check(generation);
      await client.waitUntilReady(within: readinessBudget);
      _check(generation);
      if (choice.needsModel) {
        throw const AgentCredentialsException(
          AgentCredentialsFailure.modelRequired,
        );
      }
      // Older delivered choices already configured stock and erased their key.
      // Upgrade their evidence with verification alone, preserving that fact
      // across an interrupted verification and the next restored owner.
      if (!choice.delivered) {
        await _stage(ModelAccessState.saving);
        switch (choice.kind) {
          case ModelAccessKind.savedOpenRouterKey ||
              ModelAccessKind.openRouterKey ||
              ModelAccessKind.apiKey:
            await _retry(generation, choice.requestId, () async {
              // Read only after reconciliation, so a restored uncertain save
              // never substitutes the app's newly edited key in an old action.
              final key = _keySnapshot ??=
                  choice.kind == ModelAccessKind.savedOpenRouterKey
                  ? await client.readExistingOpenRouterKey(consent: true)
                  : await readKey();
              _check(generation);
              if (key == null || key.isEmpty) {
                throw AgentCredentialsException(
                  choice.kind == ModelAccessKind.savedOpenRouterKey
                      ? AgentCredentialsFailure.keyMissing
                      : AgentCredentialsFailure.keyRejected,
                );
              }
              await client.setApiKey(
                provider: choice.provider,
                key: key,
                consent: true,
                makeDefault: false,
                requestId: choice.requestId,
              );
            });
            _check(generation);
          case ModelAccessKind.subscription:
            if (signIn == null) {
              final startId = _newCodeRequestId ?? choice.requestId;
              final started = await _retry(
                generation,
                startId,
                () => client.startOAuth(choice.provider, requestId: startId),
              );
              _check(generation);
              signIn = started;
            }
            _check(generation);
            _publish();
            var throttleDelay = const Duration(seconds: 5);
            for (;;) {
              _check(generation);
              if (!signIn!.expiresAt.isAfter(DateTime.now())) {
                throw const AgentCredentialsException(
                  AgentCredentialsFailure.oauthExpired,
                );
              }
              final AgentOAuthResult result;
              try {
                result = await client.pollOAuth(signIn!.session);
              } on AgentCredentialsException catch (error) {
                if (error.failure != AgentCredentialsFailure.rateLimited) {
                  rethrow;
                }
                _check(generation);
                _log('started', operation: 'model_oauth_backoff', error: error);
                await _pause(within: _sessionWait(throttleDelay));
                throttleDelay = Duration(
                  seconds: (throttleDelay.inSeconds * 2).clamp(5, 30),
                );
                continue;
              }
              throttleDelay = const Duration(seconds: 5);
              _check(generation);
              if (result.failure case final reason?) {
                throw AgentCredentialsException(reason);
              }
              if (result.state == AgentOAuthState.ok) break;
              if (result.state != AgentOAuthState.pending) {
                throw const AgentCredentialsException(
                  AgentCredentialsFailure.oauthFailed,
                );
              }
              await _pause(within: _sessionWait(pollInterval));
            }
        }
        await _stage(ModelAccessState.restarting);
        await _retry(
          generation,
          choice.defaultRequestId,
          () => client.setDefault(
            choice.provider,
            model: choice.modelId,
            requestId: choice.defaultRequestId,
          ),
        );
        _check(generation);
      }
      await _stage(ModelAccessState.verifying);
      final result = await _retry(
        generation,
        _verifyRequestId,
        () => client.verify(requestId: _verifyRequestId),
      );
      _check(generation);
      verification = result;
      verificationReason = result.state;
      if (result.state != AgentVerificationState.verified) {
        warning = AgentCredentialsException(switch (result.state) {
          AgentVerificationState.authFailed =>
            AgentCredentialsFailure.keyRejected,
          AgentVerificationState.unknown =>
            AgentCredentialsFailure.outcomeUnknown,
          _ => AgentCredentialsFailure.remoteFailed,
        });
      }
    } on AgentCredentialsException catch (error) {
      if (error.failure != AgentCredentialsFailure.restartFailed) rethrow;
      warning = error;
    }
    _check(generation);
    final outcome = warning?.failure == AgentCredentialsFailure.restartFailed
        ? ModelAccessState.savedRestartFailed
        : warning != null
        ? ModelAccessState.savedUnverified
        : ModelAccessState.verified;
    _log(
      warning == null ? 'ok' : 'failed',
      operation: 'model_${state.name}',
      error: warning,
      elapsed: _stageWatch.elapsed,
    );
    _stageWatch.stop();
    state = outcome;
    await _persist(() async => onOutcome?.call(outcome, verificationReason));
    _check(generation);
    // Cleanup is inside the same deadline. A late mutation or cleanup cannot
    // publish ready after timeout, cancellation or an account replacement.
    await _persist(onDelivered);
    _check(generation);
    return warning;
  }

  Future<T> _retry<T>(
    int generation,
    String id,
    Future<T> Function() action,
  ) async {
    for (var attempt = 0; ; attempt++) {
      _check(generation);
      try {
        if (_uncertain.contains(id)) {
          final status = await client.status(actionId: id);
          _check(generation);
          final receipt = status.action;
          if (receipt == null || receipt['state'] == 'unknown') {
            throw const AgentCredentialsException(
              AgentCredentialsFailure.outcomeUnknown,
            );
          }
          if (receipt['state'] == 'done') {
            if (receipt['code'] != null) {
              throw AgentCredentialsException.remote(receipt['code']);
            }
            final result = receipt['result'] as Map<String, dynamic>;
            if (result['state'] == 'applied_restart_failed') {
              throw const AgentCredentialsException(
                AgentCredentialsFailure.restartFailed,
              );
            }
            if (result['command'] == 'verify') {
              final evidence = AgentModelVerification.fromJson(result);
              if (evidence.provider == status.defaultProvider &&
                  evidence.model == status.defaultModel &&
                  evidence.credentialRevision != null &&
                  evidence.credentialRevision == status.credentialRevision) {
                return evidence as T;
              }
              // Historical success is not current readiness. Persist a new
              // action before admission, so a lost reply can be reconciled.
              _verifyRequestId = newAgentCredentialsRequestId();
              await _persist(
                () async => onVerifyRequestId?.call(_verifyRequestId),
              );
              _check(generation);
              _log('started', operation: 'model_verify_revision_changed');
              id = _verifyRequestId;
              return await runAgentCredentialsAdmission(
                    () => _check(generation),
                    () => client.verify(requestId: id),
                  )
                  as T;
            }
            if (result['command'] == 'oauth_start') {
              return AgentOAuthStart.fromJson(result) as T;
            }
            return null as T;
          }
          // A confirmed absent receipt permits the exact same action ID/body.
        }
        return await runAgentCredentialsAdmission(
          () => _check(generation),
          action,
        );
      } on AgentCredentialsException catch (error) {
        if (_cancelled) onLateFailure?.call(error);
        _check(generation);
        if (agentCredentialsOutcomeUnknown(error)) _uncertain.add(id);
        // A started receipt is terminal UNKNOWN: repeating it cannot recover a
        // saved result. Retry transport uncertainty once, with the same body/ID.
        if (attempt > 0 ||
            !const {
              AgentCredentialsFailure.unreachable,
              AgentCredentialsFailure.timedOut,
            }.contains(error.failure)) {
          rethrow;
        }
        AppLogger.instance.event(
          LogEvents.apiAgentCredentialsStarted,
          fields: {
            'operation': LogValue.token('model_access_retry'),
            'requestId': LogValue.ref(LogRef.opaque(id)),
            'count': LogValue.count(attempt + 1),
            'budgetMs': LogValue.elapsed(InteractionBudgets.modelAccessHandoff),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(error.errorCode),
          },
        );
        await _pause(within: const Duration(seconds: 2));
      }
    }
  }

  /// Validation is repeated at the point of launch, never only on receipt.
  Uri? signInUri() {
    final uri = signIn?.verificationUri;
    if (uri != null && allowedModelSignInUri(choice.provider, uri)) return uri;
    failure = AgentCredentialsFailure.oauthFailed;
    unawaited(cancel());
    _log(
      'failed',
      operation: 'model_sign_in_uri',
      error: const FormatException('sign_in_origin_refused'),
    );
    _publish();
    return null;
  }

  Duration _sessionWait(Duration delay) {
    final remaining = signIn!.expiresAt.difference(DateTime.now());
    if (remaining.isNegative) return Duration.zero;
    return delay < remaining ? delay : remaining;
  }

  Future<void> _pause({Duration? within}) {
    final wake = Completer<void>();
    _pollWake = wake;
    _pollTimer = Timer(within ?? pollInterval, () {
      if (!wake.isCompleted) wake.complete();
    });
    return wake.future;
  }

  void _wake() {
    _pollTimer?.cancel();
    final wake = _pollWake;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  Future<void> cancel() async {
    _cancelled = true;
    final stop = _stop;
    if (stop != null && !stop.isCompleted) stop.complete();
    _wake();
    await settled;
    final session = signIn;
    if (session != null && !connected) {
      _cancelRequestId ??= newAgentCredentialsRequestId();
      _log('started', operation: 'model_oauth_cancel');
      try {
        await client.cancelOAuth(session.session, requestId: _cancelRequestId!);
        _log('ok', operation: 'model_oauth_cancel');
      } on Object catch (error) {
        AppLogger.instance.event(
          agentCredentialsFailureEvent(error),
          fields: {
            'operation': LogValue.token('model_oauth_cancel'),
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.agentCredentialsRemoteFailed,
            ),
          },
        );
      }
    }
  }

  void _log(
    String outcome, {
    String operation = 'model_access_delivery',
    Object? error,
    Duration? elapsed,
  }) => AppLogger.instance.event(
    switch (outcome) {
      'started' => LogEvents.apiAgentCredentialsStarted,
      'ok' => LogEvents.apiAgentCredentialsOk,
      'timedOut' => LogEvents.apiAgentCredentialsTimedOut,
      'cancelled' => LogEvents.apiAgentCredentialsCancelled,
      _ => agentCredentialsFailureEvent(error),
    },
    fields: {
      'operation': LogValue.token(operation),
      'requestId': LogValue.ref(LogRef.opaque(choice.requestId)),
      'state': LogValue.name(state),
      if (verificationReason != null)
        'mode': LogValue.name(verificationReason!),
      'budgetMs': LogValue.elapsed(InteractionBudgets.modelAccessHandoff),
      if (elapsed != null) 'durationMs': LogValue.elapsed(elapsed),
      if (failure != null) 'reason': LogValue.name(failure!),
      if (error != null)
        ...failureReasonFields(
          error,
          fallbackCode: AppErrorCode.agentCredentialsRemoteFailed,
        ),
    },
  );

  @override
  void dispose() {
    _disposed = true;
    final stop = _stop;
    if (stop != null && !stop.isCompleted) stop.complete();
    _wake();
    super.dispose();
  }
}
