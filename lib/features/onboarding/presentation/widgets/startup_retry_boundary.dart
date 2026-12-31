// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/database/database_encryption.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_set_aside.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../settings/presentation/widgets/diagnostic_log_export_dialog.dart';
import 'startup_fresh_dialog.dart';
import 'startup_problem_view.dart';

/// Shared fail-closed startup view. Retry never grants access to unread data.
class StartupRetryBoundary extends StatefulWidget {
  const StartupRetryBoundary({
    required this.onRetry,
    this.isSlow = false,
    this.reason,
    this.errorCode,
    this.databaseFailure,
    this.confirmationReason,
    this.onStartFresh,
    this.failedAttempts = 1,
    this.step = 'local_data',
    this.body,
    this.retryUnavailable = false,
    this.restartRequired = false,
    this.onCloseApp,
    this.error,
    this.packageInfoLoader,
    super.key,
  });

  final VoidCallback onRetry;
  final bool isSlow;
  final String? reason;
  final String? errorCode;
  final DatabaseEncryptionException? databaseFailure;
  final String? confirmationReason;
  final Future<bool> Function()? onStartFresh;
  final int failedAttempts;
  final String step;
  final String? body;
  final bool retryUnavailable;

  /// The failure outlives this process: no retry is offered or run.
  final bool restartRequired;
  final VoidCallback? onCloseApp;
  final Object? error;

  @visibleForTesting
  final Future<PackageInfo> Function()? packageInfoLoader;

  @override
  State<StartupRetryBoundary> createState() => _StartupRetryBoundaryState();
}

class _StartupRetryBoundaryState extends State<StartupRetryBoundary> {
  bool _busy = false;
  bool _confirming = false;
  bool _freshFailed = false;
  bool _slowLong = false;
  String _version = '';
  Timer? _slowTimer;
  final _noticeFocus = FocusNode();
  final _slowWatch = Stopwatch();
  final _versionRetired = Completer<PackageInfo>();
  late final Future<PackageInfo> _packageInfo;

  DatabaseEncryptionException? get _databaseFailure =>
      widget.databaseFailure ??
      (widget.error is DatabaseEncryptionException
          ? widget.error as DatabaseEncryptionException
          : null);
  String? get _reason => _databaseFailure?.reason.token ?? widget.reason;
  String get _code => _freshFailed
      ? AppErrorCode.localDataSetAsideFailed
      : widget.isSlow
      ? 'startup_slow · ${widget.step}'
      : _reason ??
            widget.errorCode ??
            (widget.error is LoggableError
                ? (widget.error as LoggableError).errorCode
                : null) ??
            AppErrorCode.startupFailed;

  @override
  void initState() {
    super.initState();
    _packageInfo = Future.any([
      (widget.packageInfoLoader ?? PackageInfo.fromPlatform)(),
      _versionRetired.future,
    ]);
    _observe();
    runDetachedAction(
      event: LogEvents.uiStartupVersionDegraded,
      fields: {
        'errorCode': LogValue.errorCode(AppErrorCode.startupVersionUnavailable),
      },
      action: () async {
        final package = await _packageInfo;
        if (mounted) {
          setState(
            () => _version = '${package.version} (${package.buildNumber})',
          );
        }
      },
    );
    _focusNotice();
  }

  @override
  void didUpdateWidget(StartupRetryBoundary oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isSlow != widget.isSlow ||
        oldWidget.failedAttempts != widget.failedAttempts ||
        oldWidget.reason != widget.reason ||
        oldWidget.errorCode != widget.errorCode ||
        oldWidget.databaseFailure != widget.databaseFailure) {
      _observe();
      _focusNotice();
    }
    if (oldWidget.retryUnavailable != widget.retryUnavailable) _focusNotice();
  }

  bool get _hasNotice =>
      _freshFailed ||
      widget.retryUnavailable ||
      (isLostDatabaseKeyReason(_reason)
          ? widget.failedAttempts >= 2
          : widget.failedAttempts >= 3);

  void _focusNotice() {
    if (!_hasNotice || widget.isSlow || !isLostDatabaseKeyReason(_reason)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _noticeFocus.requestFocus();
    });
  }

  void _observe() {
    if (widget.isSlow) {
      if (_slowTimer != null) return;
      _slowWatch.start();
      AppLogger.instance.event(
        LogEvents.uiStartupSlowObserved,
        fields: {
          'step': LogValue.token(widget.step),
          'elapsedMs': LogValue.elapsed(_slowWatch.elapsed),
        },
      );
      _slowTimer = Timer(const Duration(seconds: 120), () {
        if (!mounted) return;
        setState(() => _slowLong = true);
        AppLogger.instance.event(
          LogEvents.uiStartupSlowDegraded,
          fields: {
            'step': LogValue.token(widget.step),
            'elapsedMs': LogValue.elapsed(_slowWatch.elapsed),
            'reason': LogValue.token('startup_slow'),
          },
        );
      });
      return;
    }
    _slowTimer?.cancel();
    _slowTimer = null;
    _slowWatch.reset();
    _slowWatch.stop();
    _slowLong = false;
    final failure = _databaseFailure;
    final error = failure ?? widget.error;
    AppLogger.instance.event(
      failure != null
          ? LogEvents.uiStartupDatabaseFailed
          : LogEvents.uiStartupFailureObserved,
      fields: {
        'cause': LogValue.token(
          isLostDatabaseKeyReason(_reason) ? 'lost_key' : 'unknown',
        ),
        'reason': LogValue.token(_code),
        'errorCode': LogValue.errorCode(
          _reason != null ? AppErrorCode.databaseEncryptionFailed : _code,
        ),
        'step': LogValue.token(widget.step),
        'attempt': LogValue.count(widget.failedAttempts),
        'partitionKind': LogValue.token(
          failure?.identity == null
              ? 'unknown'
              : failure!.identity!.isGuest
              ? 'guest'
              : 'account',
        ),
        if (error != null) 'errorRuntimeType': LogValue.errorType(error),
      },
      error: error,
    );
  }

  void _retry() {
    if (widget.restartRequired) return;
    AppLogger.instance.event(
      LogEvents.uiStartupRetryStarted,
      fields: {
        'step': LogValue.token(widget.step),
        'attempt': LogValue.count(widget.failedAttempts),
        'reason': LogValue.token(_code),
      },
    );
    widget.onRetry();
  }

  Future<void> _startFresh() async {
    if (_busy || _confirming) return;
    _confirming = true;
    AppLogger.instance.event(LogEvents.uiStartupFreshObserved);
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => StartupFreshDialog(
        isGuest: _databaseFailure?.identity?.isGuest ?? true,
        reason: widget.confirmationReason,
      ),
    );
    _confirming = false;
    AppLogger.instance.event(
      confirmed == true
          ? LogEvents.uiStartupFreshStarted
          : LogEvents.uiStartupFreshCancelled,
    );
    if (confirmed != true || !mounted || _busy) return;
    setState(() => _busy = true);
    // Set-aside owns the storage logs and preserves bytes before replacing
    // the partition. Never time it out into a second concurrent mutation.
    var success = false;
    var failureReported = false;
    try {
      success = await widget.onStartFresh!();
    } catch (error, stack) {
      failureReported = true;
      AppLogger.instance.event(
        LogEvents.uiStartupFreshFailed,
        fields: {
          'errorCode': LogValue.errorCode(AppErrorCode.localDataSetAsideFailed),
          'reason': LogValue.token(AppErrorCode.localDataSetAsideFailed),
          'errorRuntimeType': LogValue.errorType(error),
        },
        error: error,
        stackTrace: stack,
      );
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _freshFailed = !success;
    });
    if (success) {
      widget.onRetry();
    } else {
      if (!failureReported) {
        // The storage owner already logged the original exception and type.
        AppLogger.instance.event(
          LogEvents.uiStartupFreshFailed,
          fields: {
            'errorCode': LogValue.errorCode(
              AppErrorCode.localDataSetAsideFailed,
            ),
            'reason': LogValue.token(AppErrorCode.localDataSetAsideFailed),
          },
        );
      }
      _focusNotice();
    }
  }

  Future<void> _copy() async {
    AppLogger.instance.event(
      LogEvents.uiStartupCodeCopyStarted,
      fields: {
        'reason': LogValue.token(widget.isSlow ? 'startup_slow' : _code),
        'step': LogValue.token(widget.step),
      },
    );
    final code = _code;
    final package = await boundedOr<PackageInfo?>(
      _packageInfo,
      fallback: null,
      within: InteractionBudgets.provider,
      onFailure: LogEvents.uiStartupCodeCopyFailed,
      fields: {
        'errorCode': LogValue.errorCode(AppErrorCode.startupVersionUnavailable),
      },
    );
    if (package == null || !mounted) return;
    final copied = await boundedOr(
      Clipboard.setData(
        ClipboardData(
          text: '$code · ${package.version} (${package.buildNumber})',
        ),
      ).then((_) => true),
      fallback: false,
      within: InteractionBudgets.provider,
      onFailure: LogEvents.uiStartupCodeCopyFailed,
      fields: {
        'errorCode': LogValue.errorCode(AppErrorCode.startupCodeCopyFailed),
      },
    );
    if (!copied) return;
    AppLogger.instance.event(
      LogEvents.uiStartupCodeCopyOk,
      fields: {
        'reason': LogValue.token(widget.isSlow ? 'startup_slow' : _code),
        'step': LogValue.token(widget.step),
      },
    );
    if (mounted) {
      AppFeedback.success(
        context,
        AppLocalizations.of(context)!.startupErrorCodeCopied,
      );
    }
  }

  @override
  void dispose() {
    _slowTimer?.cancel();
    _versionRetired.completeError(
      const AsyncOperationCancelledException('startup_view_retired'),
    );
    _noticeFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => StartupProblemView(
    code: _code,
    version: _version,
    lostKey: isLostDatabaseKeyReason(_reason),
    isSlow: widget.isSlow,
    slowLong: _slowLong,
    attempts: widget.failedAttempts,
    busy: _busy,
    freshFailed: _freshFailed,
    retryUnavailable: widget.retryUnavailable,
    restartRequired: widget.restartRequired,
    body: widget.body,
    noticeFocus: _noticeFocus,
    onRetry: _retry,
    onStartFresh: widget.onStartFresh == null || widget.restartRequired
        ? null
        : _startFresh,
    onCloseApp: widget.onCloseApp,
    onExport: () => showDiagnosticLogExport(context, source: 'startup_screen'),
    onCopy: _copy,
  );
}
