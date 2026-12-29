// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../api/api_logging_interceptor.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_fields.dart';
import '../logging/log_events.dart';
import '../e2e/protocol/protocol.dart' show canonicalString;
import 'boot_pairing_log.dart';
import 'boot_pairing_diagnostics.dart';
import 'boot_admission.dart';
import 'byoc_models.dart';
import 'cloud_init_renderer.dart';
import 'provisioning_state.dart';

/// The account's E2E owner supplies protected keys, choice and receipt storage.
abstract interface class ByocBootPairingOwner {
  Future<Map<String, dynamic>> prepare({
    required String operationId,
    required String url,
    required String provider,
  });
  Future<Map<String, dynamic>> pending();
  Future<Map<String, dynamic>> serverChallenge(String serverId);
  Future<Map<String, dynamic>> select(
    Map<String, dynamic> envelope,
    String serverId,
  );
  Future<void> finish(Map<String, dynamic> envelope);
  Future<Map<String, dynamic>> pollProof();
  Future<Map<String, dynamic>> rejectProof(Map<String, dynamic> candidate);
  Future<void> retire();
  Future<Map<String, dynamic>> cancelProof();
}

typedef BootMailboxRequest =
    Future<Map<String, dynamic>> Function(
      String url,
      String binding,
      String operation,
      Map<String, dynamic> body,
    );

/// TLS mailbox requests. Account bearers and Guest device proofs never enter
/// cloud-init. Provider API tokens belong to the separate cloud clients.
final class ByocBootMailbox {
  ByocBootMailbox(
    this.accountToken, {
    HttpClientAdapter? adapter,
    this.deadline = const Duration(seconds: 20),
    this.admission,
  }) : dio = Dio(BaseOptions(connectTimeout: const Duration(seconds: 15))) {
    ApiLoggingInterceptor.attachTo(dio);
    if (adapter != null) dio.httpClientAdapter = adapter;
  }
  final Dio dio;
  final Future<String?> Function() accountToken;
  final BootAdmission? admission;
  final Duration deadline;
  final _requests = <CancelToken>{};
  bool _retired = false;

  /// Close account-owned I/O now; admitted key/journal writes stay joined.
  void retire() {
    if (_retired) return;
    _retired = true;
    bootPairingLog('boot_mailbox_retire', 'cancelled', count: _requests.length);
    for (final request in _requests) {
      request.cancel();
    }
    dio.close(force: true);
  }

  Future<Map<String, dynamic>> request(
    String url,
    String binding,
    String operation,
    Map<String, dynamic> body,
  ) => BootPairingDiagnostics.run(
    'mailbox',
    () => _requestOwned(url, binding, operation, body),
  );

  Future<Map<String, dynamic>> _requestOwned(
    String url,
    String binding,
    String operation,
    Map<String, dynamic> body,
  ) async {
    final diagnostics = BootPairingDiagnostics.current!;
    if (_retired) {
      const error = ByocException(ByocFailure.unknown);
      bootPairingLog('boot_mailbox', 'blocked', error: error);
      throw error;
    }
    final cancellation = CancelToken();
    _requests.add(cancellation);
    final watch = Stopwatch()..start();
    var requestStarted = false;
    bootPairingLog('boot_mailbox', 'started');
    try {
      final result = await bounded(
        _request(
          url,
          binding,
          operation,
          body,
          cancellation,
          () => requestStarted = true,
        ),
        within: deadline,
        onTimeout: LogEvents.apiHermesConnectTimedOut,
        fields: {'operation': LogValue.token('boot_mailbox')},
        // This request boundary (or its enclosing manual owner) reports every failure.
        reportError: (error, _) => diagnostics.retain(error),
      );
      if (_retired || cancellation.isCancelled) {
        throw const ByocException.conflict(
          ByocConflict.mailboxRetiredAfterRequest,
        );
      }
      bootPairingLog('boot_mailbox', 'ok', elapsed: watch.elapsed);
      return result;
    } on TimeoutException {
      final failure = ByocException(
        ByocFailure.unknown,
        timedOut: true,
        fromBootRelay: requestStarted,
      );
      bootPairingLog('boot_mailbox', 'timedOut', error: failure);
      throw failure;
    } on Object catch (error) {
      if (error is ByocException && error.timedOut) {
        bootPairingLog(
          'boot_mailbox',
          'timedOut',
          error: error,
          elapsed: watch.elapsed,
        );
      } else if (diagnostics.owner == 'mailbox') {
        AppLogger.instance.event(
          LogEvents.apiBootMailboxFailed,
          fields: {
            ...diagnostics.fields,
            'operation': LogValue.token('boot_mailbox'),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
            'causeType': LogValue.errorType(error),
            'errorRuntimeType': LogValue.errorType(error),
            'reason': LogValue.token(bootFailureReason(error)),
            'mailboxOperation': LogValue.token(operation),
            if (error is ByocException && error.httpStatus != null)
              'httpStatus': LogValue.number(error.httpStatus!),
            if (bootRelayError(error) case final relayError?)
              'relayError': LogValue.token(relayError),
            'errorCode': LogValue.errorCode(
              bootFailureCode(error, operation: 'boot_mailbox'),
            ),
          },
        );
      }
      if (error is ByocException) {
        throw ByocException(
          error.failure,
          timedOut: error.timedOut,
          httpStatus: error.httpStatus,
          relayError: error.relayError,
          providerCode: error.providerCode,
          diagnosis: error.diagnosis,
          conflict: error.conflict,
          fromBootRelay: error.fromBootRelay || requestStarted,
        );
      }
      // Admission and local canonicalization happen before network I/O. Keep
      // their original types so secure-storage errors never blame the relay.
      if (!requestStarted || error is BootAdmissionException) rethrow;
      throw ByocException(
        ByocFailure.unknown,
        fromBootRelay: true,
        diagnosis: diagnoseFailure(
          error,
          fallbackCode: AppErrorCode.byocOperationFailed,
        ),
      );
    } finally {
      cancellation.cancel();
      _requests.remove(cancellation);
    }
  }

  Future<Map<String, dynamic>> _request(
    String url,
    String binding,
    String operation,
    Map<String, dynamic> body,
    CancelToken cancellation,
    void Function() onRequest,
  ) async {
    final u = Uri.parse(
      url,
    ).replace(scheme: 'https', queryParameters: {'binding': binding});
    try {
      final data = canonicalString({
        'extension': 'boot_pairing_v1',
        'operation': operation,
        'body': body,
      });
      final headers = <String, dynamic>{};
      if (operation == 'reserve' || operation == 'grant') {
        final token = await accountToken();
        if (token != null) {
          headers['authorization'] = 'Bearer $token';
        } else {
          final signer = admission;
          if (signer == null) {
            throw const BootAdmissionException(
              BootAdmissionFailure.invalid,
              reason: BootAdmissionReason.identityUnavailable,
            );
          }
          headers['X-Unbound-Boot-Proof'] = await signer.proof(
            u.toString(),
            utf8.encode(data),
          );
        }
      }
      // Admission may await secure storage or account refresh. Retirement must
      // fence that await before any request leaves the partition.
      if (_retired || cancellation.isCancelled) {
        throw const ByocException.conflict(
          ByocConflict.mailboxRetiredBeforeRequest,
        );
      }
      Response<ResponseBody> response;
      try {
        onRequest();
        response = await dio.postUri<ResponseBody>(
          u,
          cancelToken: cancellation,
          data: data,
          options: Options(
            // A relay restart can close an idle socket before Dart processes
            // EOF. Keep every pairing POST out of the pool, including poll,
            // so select never inherits that socket or needs a blind replay.
            persistentConnection: false,
            followRedirects: false,
            contentType: 'application/json',
            responseType: ResponseType.stream,
            headers: headers,
            // Preserve account HTTP diagnostics; Guest refusals use typed codes.
            validateStatus: headers.containsKey('X-Unbound-Boot-Proof')
                ? (status) => status != null
                : null,
            sendTimeout: const Duration(seconds: 15),
            receiveTimeout: const Duration(seconds: 15),
          ),
        );
      } on DioException catch (error) {
        final rejected = error.response;
        final data = rejected?.data;
        if (error.type != DioExceptionType.badResponse ||
            rejected == null ||
            data is! ResponseBody) {
          rethrow;
        }
        // Dio already emitted its metadata-only HTTP failure. Decode only the
        // bounded stream, retaining no response text in the typed exception.
        response = Response<ResponseBody>(
          requestOptions: rejected.requestOptions,
          statusCode: rejected.statusCode,
          data: data,
        );
      }
      final status = response.statusCode;
      final httpTimedOut = status == 408 || status == 504;
      ByocException invalidResponse(
        String reason, {
        BootRelayError? relayError,
      }) => ByocException(
        ByocFailure.unknown,
        timedOut: httpTimedOut,
        httpStatus: status,
        relayError: relayError,
        diagnosis: (
          reason: reason,
          // Proxies can refuse a request without a JSON body. Preserve the
          // HTTP classification even when the optional error code is lost.
          code: status != null && status >= 400
              ? ByocException(ByocFailure.unknown, httpStatus: status).errorCode
              : AppErrorCode.bootResponseInvalid,
        ),
      );
      final stream = response.data?.stream;
      if (stream == null) {
        throw invalidResponse('response_missing');
      }
      final bytes = <int>[];
      await for (final chunk in stream) {
        if (bytes.length + chunk.length > 1500000) {
          throw invalidResponse('response_limit_exceeded');
        }
        bytes.addAll(chunk);
      }
      final failed = response.statusCode == null || response.statusCode! >= 300;
      dynamic result;
      try {
        result = jsonDecode(utf8.decode(bytes));
      } on FormatException {
        throw invalidResponse(
          'response_unparseable',
          relayError: BootRelayError.unparseable,
        );
      }
      if (failed) {
        final code = result is Map<String, dynamic> ? result['error'] : null;
        final failure = BootAdmissionFailure.fromCode(code);
        if (failure != null) {
          final error = BootAdmissionException(failure);
          throw error;
        }
        final relayError = BootRelayError.fromCode(code);
        throw ByocException(
          (operation == 'grant' || operation == 'reserve') &&
                  (relayError == BootRelayError.quotaExceeded ||
                      relayError == BootRelayError.cloudBindingQuotaExceeded)
              ? ByocFailure.agentLimitReached
              : ByocFailure.unknown,
          // A gateway deadline cannot confirm the outcome of a boot write.
          timedOut: relayError == BootRelayError.other && httpTimedOut,
          httpStatus: response.statusCode,
          relayError: relayError,
        );
      }
      if (result is! Map<String, dynamic>) {
        throw invalidResponse('response_invalid_shape');
      }
      return result;
    } on DioException catch (error) {
      if ({
        DioExceptionType.connectionTimeout,
        DioExceptionType.sendTimeout,
        DioExceptionType.receiveTimeout,
      }.contains(error.type)) {
        throw const ByocException(
          ByocFailure.unknown,
          timedOut: true,
          fromBootRelay: true,
        );
      }
      throw ByocException(
        ByocFailure.unknown,
        httpStatus: error.response?.statusCode,
        diagnosis: diagnoseFailure(
          error,
          fallbackCode: AppErrorCode.byocOperationFailed,
        ),
      );
    }
  }
}

/// Both endpoints dial the mailbox. No inbound VM port or SAS prompt is used.
final class BootPairingCoordinator implements RetirableConnectorReachability {
  BootPairingCoordinator({
    required this.ownerForPlan,
    required this.mailbox,
    required this.onPaired,
    this.pollInterval = const Duration(seconds: 2),
  });

  /// Manual delivery has no cloud plan; it supplies its protected owner directly.
  BootPairingCoordinator.manual({
    required this.mailbox,
    this.pollInterval = const Duration(seconds: 2),
  }) : ownerForPlan = null,
       onPaired = null;

  final ByocBootPairingOwner Function(ProvisioningPlan)? ownerForPlan;
  final BootMailboxRequest mailbox;
  final Future<void> Function(ProvisioningPlan, ByocBootPairingOwner)? onPaired;
  final Duration pollInterval;
  int _generation = 0;
  Completer<void> _waitCancelled = Completer<void>();

  Future<String> bootstrap(
    ProvisioningPlan plan,
    CloudInitParameters release,
    String url,
    int maxBytes,
  ) => BootPairingDiagnostics.run(
    'boot_bootstrap',
    () => _bootstrap(plan, release, url, maxBytes),
  );

  Future<String> _bootstrap(
    ProvisioningPlan plan,
    CloudInitParameters release,
    String url,
    int maxBytes,
  ) async {
    BootPairingDiagnostics.current!.operationId = plan.operationId;
    bootPairingLog('boot_bootstrap', 'started');
    final generation = _generation;
    ByocBootPairingOwner? preparedOwner;
    var granted = false;
    var stage = 'prepare';
    try {
      final owner = ownerForPlan!(plan);
      preparedOwner = owner;
      final input = await owner.prepare(
        operationId: plan.operationId,
        url: url,
        provider: plan.provider.name,
      );
      if (generation != _generation) {
        throw const ByocException.conflict(
          ByocConflict.bootstrapRetiredAfterPrepare,
        );
      }
      final setup = input['setup'] as Map<String, dynamic>;
      stage = 'before_grant_render';
      // Validate the full cloud input before spending a relay allocation.
      CloudInitRenderer().render(
        release.withBootPairing(input),
        maxBytes: maxBytes,
      );
      stage = 'grant';
      final grant = await _grant(input, url);
      granted = true;
      stage = 'generation';
      if (generation != _generation) {
        throw const ByocException.conflict(
          ByocConflict.bootstrapRetiredAfterGrant,
        );
      }
      stage = 'after_grant_render';
      final output = CloudInitRenderer().render(
        release.withBootPairing({
          ...input,
          'candidate_token': grant['candidate_token'],
        }),
        maxBytes: maxBytes,
      );
      stage = 'reserve';
      await mailbox(url, setup['binding'] as String, 'reserve', {
        'setup': setup,
        'setup_signature': input['setup_signature'],
        'grant': grant['grant'],
      });
      stage = 'generation';
      if (generation != _generation) {
        throw const ByocException.conflict(
          ByocConflict.bootstrapRetiredAfterReserve,
        );
      }
      bootPairingLog('boot_bootstrap', 'ok');
      return output;
    } on Object catch (error) {
      bootPairingLog('boot_bootstrap', 'failed', error: error, stage: stage);
      // No VM can have received these bytes before bootstrap returns. Cleanup
      // is secondary even when the reserve result is unknown or storage fails.
      try {
        if (preparedOwner != null) {
          if (granted) {
            await retireOwner(preparedOwner);
          } else {
            await preparedOwner.retire();
          }
        }
      } on Object catch (cleanupError) {
        final timedOut =
            cleanupError is TimeoutException ||
            cleanupError is ByocException && cleanupError.timedOut;
        AppLogger.instance.event(
          timedOut
              ? LogEvents.apiBootCleanupTimedOut
              : LogEvents.apiBootCleanupFailed,
          fields: {
            'operation': LogValue.token('boot_prepare_cleanup'),
            'stage': LogValue.token(stage),
            'reason': LogValue.token(bootFailureReason(cleanupError)),
            'causeType': LogValue.errorType(cleanupError),
            'errorCode': LogValue.errorCode(bootFailureCode(cleanupError)),
          },
        );
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _grant(
    Map<String, dynamic> input,
    String url,
  ) async {
    final setup = input['setup'] as Map<String, dynamic>;
    final reservation = {
      'setup': setup,
      'setup_signature': input['setup_signature'],
    };
    final grant = await mailbox(
      url,
      setup['binding'] as String,
      'grant',
      reservation,
    );
    if (grant['type'] != 'boot_grant' ||
        grant['grant'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(grant['grant'] as String) ||
        grant['candidate_token'] is! String ||
        !RegExp(
          r'^[0-9a-f]{64}$',
        ).hasMatch(grant['candidate_token'] as String)) {
      throw const ByocException.conflict(ByocConflict.grantResponseInvalid);
    }
    return grant;
  }

  /// Same account admission and expiry as cloud delivery, without cloud facts.
  Future<Map<String, dynamic>> reserveManual(
    ByocBootPairingOwner owner, {
    required String operationId,
    required String url,
  }) async {
    final generation = _generation;
    final input = await owner.prepare(
      operationId: operationId,
      url: url,
      provider: 'manual',
    );
    final setup = input['setup'] as Map<String, dynamic>;
    if (generation != _generation) {
      throw const ByocException.conflict(
        ByocConflict.manualRetiredAfterPrepare,
      );
    }
    final grant = await _grant(input, url);
    if (generation != _generation) {
      throw const ByocException.conflict(ByocConflict.manualRetiredAfterGrant);
    }
    final result = await mailbox(url, setup['binding'] as String, 'reserve', {
      'setup': setup,
      'setup_signature': input['setup_signature'],
      'grant': grant['grant'],
    });
    if (generation != _generation) {
      // Cancellation can race the reserve response. Retire the now-admitted
      // route even if local retirement already erased its capability.
      await mailbox(
        url,
        setup['binding'] as String,
        'cancel',
        await owner.cancelProof(),
      );
      throw const ByocException.conflict(
        ByocConflict.manualRetiredAfterReserve,
      );
    }
    if (result['type'] != 'reserved') {
      throw const ByocException.conflict(ByocConflict.reserveResponseInvalid);
    }
    return {...input, 'candidate_token': grant['candidate_token']};
  }

  @override
  void cancelPendingWait() {
    _generation++;
    _waitCancelled.complete();
    _waitCancelled = Completer<void>();
    bootPairingLog('boot_wait', 'cancelled');
  }

  @override
  Future<void> retire(ProvisioningPlan plan) async {
    cancelPendingWait();
    await retireOwner(ownerForPlan!(plan));
  }

  Future<void> retireOwner(ByocBootPairingOwner owner) async {
    Map<String, dynamic>? saved;
    try {
      saved = await owner.pending();
    } on FormatException catch (error) {
      if (error.message == 'pair_expired') {
        // The relay retires an expired route itself; there is nothing to
        // cancel remotely. The pairing owner reports the expiry once.
        bootPairingLog('boot_cancel_state', 'expired');
      } else {
        AppLogger.instance.event(
          LogEvents.apiHermesConnectDegraded,
          fields: {
            'operation': LogValue.token('boot_cancel_state'),
            'stage': LogValue.token('boot_cancel_state'),
            'gateway': LogValue.ref(
              LogRef.gateway(saved?['setup']?['binding']),
            ),
            'causeType': LogValue.errorType(error),
            'errorRuntimeType': LogValue.errorType(error),
            'reason': LogValue.token(bootFailureReason(error)),
            'errorCode': LogValue.errorCode(AppErrorCode.byocStateConflict),
          },
        );
      }
    }
    // Paired authority survives cloud cleanup. The Delete flow retires its
    // mailbox with the owner key after cloud success, before local key erasure.
    if (saved?['state'] == 'paired') return;
    await owner.retire();
    if (saved != null) {
      final setup = saved['setup'] as Map<String, dynamic>;
      await mailbox(
        setup['url'] as String,
        setup['binding'] as String,
        'cancel',
        await owner.cancelProof(),
      );
    }
  }

  @override
  Future<void> waitForConnector(ProvisioningPlan plan, String serverId) async {
    final owner = ownerForPlan!(plan);
    await waitForOwner(owner, serverId, onPaired: () => onPaired!(plan, owner));
  }

  Future<void> waitForOwner(
    ByocBootPairingOwner owner,
    String serverId, {
    required Future<void> Function() onPaired,
    void Function()? onVerifying,
    void Function()? onWaiting,
  }) async {
    final generation = _generation, watch = Stopwatch()..start();
    final cancelled = _waitCancelled.future;
    void current() {
      if (generation != _generation) {
        throw const ByocException.conflict(ByocConflict.pairingWaitRetired);
      }
    }

    bootPairingLog('boot_wait', 'started');
    try {
      final saved = await owner.pending();
      current();
      if (saved['state'] == 'paired') {
        await onPaired();
        current();
        return;
      }
      final setup = saved['setup'] as Map<String, dynamic>;
      final url = setup['url'] as String, binding = setup['binding'] as String;
      if (saved['selected'] == null) {
        await mailbox(
          url,
          binding,
          'server',
          await owner.serverChallenge(serverId),
        );
      }
      current();
      while (true) {
        final poll = await owner.pollProof();
        current();
        Map<String, dynamic> result;
        try {
          result = await bounded(
            mailbox(url, binding, 'poll', poll),
            within: const Duration(seconds: 20),
            onTimeout: LogEvents.apiHermesConnectTimedOut,
            // The enclosing pairing boundary owns the terminal poll failure.
            reportError: BootPairingDiagnostics.current == null
                ? null
                : (error, _) => BootPairingDiagnostics.current!.retain(error),
          );
        } on Object catch (error) {
          current();
          if (!_retryablePoll(error)) rethrow;
          // Poll is read-only. Background network loss says nothing about
          // connector readiness; the next proof still checks signed expiry.
          bootPairingLog('boot_poll_retry', 'degraded', error: error);
          await _pause(cancelled);
          current();
          continue;
        }
        current();
        if (result['receipt'] case final Map<String, dynamic> receipt) {
          onVerifying?.call();
          await owner.finish(receipt);
          current();
          await onPaired();
          current();
          bootPairingLog('boot_wait', 'ok', elapsed: watch.elapsed);
          return;
        }
        final pending = await owner.pending();
        current();
        Map<String, dynamic>? selection =
            pending['selection'] as Map<String, dynamic>?;
        if (selection == null) {
          final candidates = result['candidates'];
          if (candidates is! List || candidates.length > 8) {
            throw const ByocException(ByocFailure.unknown);
          }
          for (final candidate in candidates) {
            try {
              onVerifying?.call();
              selection = await owner.select(
                candidate['envelope'] as Map<String, dynamic>,
                serverId,
              );
              current();
              break;
            } on FormatException catch (error) {
              if (error.message != 'candidate_rejected') rethrow;
              // A candidate cannot claim a route merely by reaching it first.
              AppLogger.instance.event(
                LogEvents.apiProviderFailed,
                fields: {
                  'operation': LogValue.token('boot_candidate'),
                  'causeType': LogValue.errorType(error),
                  'errorRuntimeType': LogValue.errorType(error),
                  'reason': LogValue.token(bootFailureReason(error)),
                  'errorCode': LogValue.errorCode(
                    AppErrorCode.byocStateConflict,
                  ),
                },
              );
              current();
              await mailbox(
                url,
                binding,
                'reject',
                await owner.rejectProof(candidate as Map<String, dynamic>),
              );
              current();
              onWaiting?.call();
            }
          }
        }
        if (selection != null && pending['state'] != 'expired') {
          current();
          await mailbox(url, binding, 'select', selection);
          current();
        }
        await _pause(cancelled);
        current();
      }
    } on Object catch (error) {
      bootPairingLog(
        'boot_wait',
        error is TimeoutException ? 'timedOut' : 'failed',
        error: error,
        elapsed: watch.elapsed,
      );
      rethrow;
    }
  }

  bool _retryablePoll(Object error) =>
      error is TimeoutException ||
      error is ByocException &&
          (error.timedOut ||
              error.httpStatus == 408 ||
              error.httpStatus == 429 ||
              (error.httpStatus ?? 0) >= 500 ||
              error.errorCode == AppErrorCode.networkUnavailable ||
              error.errorCode == AppErrorCode.providerNetworkError);

  Future<void> _pause(Future<void> cancelled) async {
    final tick = Completer<void>();
    final timer = Timer(pollInterval, tick.complete);
    try {
      await Future.any([tick.future, cancelled]);
    } finally {
      timer.cancel();
    }
  }
}
