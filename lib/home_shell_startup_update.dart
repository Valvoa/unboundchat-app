// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/errors/exceptions.dart';
import 'core/navigation/update_flow_admission.dart';
import 'features/settings/presentation/widgets/update_dialog.dart';
import 'services/logging/app_logger.dart';
import 'services/logging/log_events.dart';
import 'services/logging/log_fields.dart';
import 'services/sync/sync_unlock_state.dart';
import 'services/update/update_provider.dart';

@visibleForTesting
final homeShellAndroidStartupUpdatesProvider = Provider<bool>(
  (_) => Platform.isAndroid,
);

enum _StartupUpdatePresentation { idle, waitingForStartupDelay, pending }

/// Presents startup update offers from the mounted Home shell.
class HomeShellStartupUpdate {
  HomeShellStartupUpdate(
    this._context,
    this._ref, {
    required bool Function() canPresentOnHome,
  }) : _canPresentOnHome = canPresentOnHome;

  final BuildContext _context;
  final WidgetRef _ref;
  final bool Function() _canPresentOnHome;
  var _presentation = _StartupUpdatePresentation.idle;
  Object? _handoffOffer;
  bool _presentationScheduled = false;

  void listen() {
    if (!_ref.read(homeShellAndroidStartupUpdatesProvider)) return;
    _ref.listen(
      syncUnlockStateProvider.select((state) => state.isUnlockRequired),
      (wasRequired, isRequired) {
        if (wasRequired == true && !isRequired) _schedulePendingPresentation();
      },
    );
    _ref.listen(updateNotifierProvider.select((state) => state.hasUpdate), (
      _,
      hasUpdate,
    ) {
      if (!hasUpdate) _clearPresentation();
    });
  }

  void dispose() => _clearPresentation();

  void _clearPresentation() {
    _presentation = _StartupUpdatePresentation.idle;
    _handoffOffer = null;
  }

  Future<void> check() => _reportFailure(() async {
    final isAndroid = _ref.read(homeShellAndroidStartupUpdatesProvider);
    if (!isAndroid && !Platform.isWindows) return;

    final notifier = _ref.read(updateNotifierProvider.notifier);
    final directAndroid = isAndroid && notifier.isDirectAndroidBuild;
    final previousOffer = directAndroid
        ? _ref.read(updateNotifierProvider).lastResult
        : null;
    await notifier.checkOnStartup();
    if (!_context.mounted) return;

    final update = _ref.read(updateNotifierProvider);
    if (!update.hasUpdate) return;
    final admission = _ref.read(updateFlowAdmissionProvider);
    final wasReturnOwned = admission.isReturnOwned(previousOffer);
    // Return ownership survives Back and barrier dismissal during the check.
    if (previousOffer != null &&
        !update.isForced &&
        wasReturnOwned &&
        update.updateInfo?.androidVersion ==
            previousOffer.updateInfo?.androidVersion &&
        update.lastResult?.latestBuildCode == previousOffer.latestBuildCode) {
      return;
    }
    final handoff = directAndroid
        ? admission.returnOfferCompletion(_context, update.lastResult)
        : null;
    // A replacement still needs Home admission after the old route retires.
    final needsHomeAdmission =
        handoff != null ||
        (wasReturnOwned && !identical(previousOffer, update.lastResult));

    if (isAndroid) {
      _presentation = _StartupUpdatePresentation.waitingForStartupDelay;
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
    if (handoff != null) await handoff;
    if (!_context.mounted) return;

    if (!isAndroid) {
      if (!_ref.read(syncUnlockStateProvider).isUnlockRequired) {
        showUpdateDialog(_context, _ref);
      }
      return;
    }
    if (_presentation == _StartupUpdatePresentation.waitingForStartupDelay) {
      _handoffOffer = needsHomeAdmission ? update.lastResult : null;
      _presentation = _StartupUpdatePresentation.pending;
      _schedulePendingPresentation();
    }
  });

  void onUnlockPromptClosed() {
    if (!_context.mounted) return;
    if (_ref.read(homeShellAndroidStartupUpdatesProvider)) {
      _schedulePendingPresentation();
    } else {
      showUpdateDialog(_context, _ref);
    }
  }

  void _schedulePendingPresentation({bool requestFrame = true}) {
    if (_presentation != _StartupUpdatePresentation.pending) return;
    final binding = WidgetsBinding.instance;
    if (requestFrame) binding.ensureVisualUpdate();
    if (_presentationScheduled) return;
    _presentationScheduled = true;
    binding.addPostFrameCallback((_) {
      void present() {
        _presentationScheduled = false;
        unawaited(
          _reportFailure(() async {
            if (!_context.mounted ||
                _presentation != _StartupUpdatePresentation.pending ||
                _ref.read(syncUnlockStateProvider).isUnlockRequired) {
              return;
            }
            if (_handoffOffer case final offer?) {
              if (!identical(
                _ref.read(updateNotifierProvider).lastResult,
                offer,
              )) {
                _clearPresentation();
                return;
              }
              if (!_canPresentOnHome()) {
                // A cover or another route can outlast the dialog transition.
                _schedulePendingPresentation(requestFrame: false);
                return;
              }
            }
            _clearPresentation();
            showUpdateDialog(_context, _ref);
          }),
        );
      }

      if (_handoffOffer != null) {
        // Navigator completes route retirement in microtasks after paint.
        Timer.run(present);
      } else {
        scheduleMicrotask(present);
      }
    });
  }

  Future<void> _reportFailure(Future<void> Function() action) async {
    try {
      await action();
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiStartupUpdateCheckFailed,
        fields: {
          'operation': LogValue.token('startup_check'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          'entityKind': LogValue.token('app_update'),
        },
        error: error,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }
}
