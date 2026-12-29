// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthException;

import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../services/deep_link/deep_link_service.dart';
import '../../../../services/deep_link/owned_auth_callbacks.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/logging/failure_diagnostics.dart';
import '../../../../services/sync/sync_auth_service.dart';
import '../../../../services/sync/bounded_postgrest.dart';
import '../../../../services/sync/sync_types.dart';
import '../../../../services/sync/sync_providers.dart';
import 'settings_service_providers.dart' show appLockServiceProvider;

/// Presentation receives only categories, never server messages or credentials.
enum PasswordResetRequestFailure {
  network,
  rateLimited,
  outcomeUnknown,
  failed,
}

/// Maps service errors to local text without passing SDK details to widgets.
PasswordResetRequestFailure classifyPasswordResetRequestFailure(Object error) {
  if (error is SyncReasonException &&
      error.reason == SyncStatusReason.networkErrorWillRetry) {
    return PasswordResetRequestFailure.network;
  }
  if (error is TimeoutException || error is BoundedRemoteTimeout) {
    return PasswordResetRequestFailure.outcomeUnknown;
  }
  if (error is AuthException && error.statusCode == '429') {
    return PasswordResetRequestFailure.rateLimited;
  }
  return PasswordResetRequestFailure.failed;
}

/// Categorical recovery progress; callback contents never reach presentation.
final passwordRecoveryEventsProvider = StreamProvider<OwnedAuthRecoveryState>((
  ref,
) {
  final callbacks = ref.watch(deepLinkServiceProvider).ownedAuthCallbacks;
  if (callbacks == null) return Stream.value(OwnedAuthRecoveryState.none);
  return Stream.multi((events) {
    final subscription = callbacks.recoveryStateStream.listen(
      events.add,
      onError: (Object error, StackTrace stack) {
        _reportRecoveryFailure(error);
        events.add(callbacks.recoveryState);
      },
      onDone: events.close,
    );
    // Attach before reading the snapshot so an intervening event is not lost.
    events.add(callbacks.recoveryState);
    events.onCancel = subscription.cancel;
  });
});

/// Recovery is a projection inside the normal lock and identity shell.
final passwordRecoveryVisibleProvider = Provider<bool>((ref) {
  final events = ref.watch(passwordRecoveryEventsProvider);
  final callbacks = ref.watch(deepLinkServiceProvider).ownedAuthCallbacks;
  final recovery = events.asData?.value ?? callbacks?.recoveryState;
  return recovery != null && recovery != OwnedAuthRecoveryState.none;
});

/// Outcomes do not expose SDK exceptions or provider-supplied strings.
enum PasswordRecoveryResult { success, unavailable, failed, samePassword }

/// Opaque form operations; passwords are arguments, never provider state.
/// Unavailable forms retain an exact non-authorizing Close operation.
abstract interface class PasswordRecoveryFormAuthority {
  bool get isCurrent;
  Future<PasswordRecoveryResult> submit(String password);
  Future<bool> dismiss();
  Future<void> close();
}

/// Captures one service owner, including dismissal when password proof is absent.
final passwordRecoveryAuthorityProvider =
    Provider.autoDispose<PasswordRecoveryFormAuthority?>((ref) {
      ref.watch(passwordRecoveryEventsProvider);
      ref.watch(syncAuthStateProvider);
      final identity = ref.watch(localDataIdentityProvider);
      final partition = ref.watch(localDataPartitionControllerProvider);
      final access = ref.watch(localDataPartitionAccessProvider);
      final lock = ref.watch(appLockServiceProvider);
      if (lock.isLocked ||
          !lock.isResolved ||
          !partition.isReady ||
          partition.activeIdentity != identity ||
          access != LocalDataPartitionAccess.ready) {
        return null;
      }
      final auth = ref.watch(syncAuthProvider);
      final dismissal = auth.capturePasswordRecoveryDismissal();
      if (dismissal == null) return null;
      final form = _OwnedPasswordRecoveryFormAuthority(
        auth,
        auth.capturePasswordRecoveryAuthority(),
        dismissal,
      );
      ref.onDispose(() {
        // The service retains its actual account lease. This adapter also joins its
        // admitted effect before retiring the exact session observer.
        unawaited(
          form.close().then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) =>
                _reportRecoveryFailure(error),
          ),
        );
      });
      return form;
    });

final class _OwnedPasswordRecoveryFormAuthority
    implements PasswordRecoveryFormAuthority {
  _OwnedPasswordRecoveryFormAuthority(
    this._auth,
    this._authority,
    this._dismissal,
  );
  final SyncAuthService _auth;
  final SyncPasswordRecoveryAuthority? _authority;
  final OwnedAuthRecoveryDismissal _dismissal;
  Future<PasswordRecoveryResult>? _pending;
  Future<bool>? _dismissing;
  Future<void>? _closing;
  bool _retired = false;

  @override
  bool get isCurrent =>
      !_retired && _dismissing == null && (_authority?.isCurrent ?? false);

  @override
  Future<PasswordRecoveryResult> submit(String password) {
    final authority = _authority;
    if (!isCurrent || authority == null || _pending != null) {
      return Future.value(PasswordRecoveryResult.unavailable);
    }
    final operation = _auth
        .updatePasswordForRecovery(authority: authority, password: password)
        .then(
          (result) {
            if (result.success) return PasswordRecoveryResult.success;
            // The service reopens this form after a definite refusal only when
            // the link is still usable; otherwise the link is used up.
            if (!isCurrent) return PasswordRecoveryResult.unavailable;
            return result is SyncPasswordUpdateRefused &&
                    result.refusal == SyncPasswordUpdateRefusal.samePassword
                ? PasswordRecoveryResult.samePassword
                : PasswordRecoveryResult.failed;
          },
          onError: (Object error, StackTrace stack) {
            _reportRecoveryFailure(error);
            return isCurrent
                ? PasswordRecoveryResult.failed
                : PasswordRecoveryResult.unavailable;
          },
        );
    _pending = operation;
    return operation.whenComplete(() {
      if (identical(_pending, operation)) _pending = null;
    });
  }

  @override
  Future<bool> dismiss() {
    if (_pending != null || _retired) return Future.value(false);
    return _dismissing ??= _dismiss();
  }

  Future<bool> _dismiss() async {
    try {
      // Only the service may enter the real account lease and retire this exact
      // journal target. False preserves claimed/committed or newer-owner debt.
      final dismissed = await _auth.dismissPasswordRecovery(_dismissal);
      if (dismissed) {
        _retired = true;
        await _authority?.close();
      }
      return dismissed;
    } finally {
      _dismissing = null;
    }
  }

  @override
  Future<void> close() {
    _retired = true;
    return _closing ??= _close();
  }

  Future<void> _close() async {
    try {
      await _pending;
      await _dismissing;
    } finally {
      await _authority?.close();
    }
  }
}

/// Form progress contains no password, account identifier or callback material.
final class PasswordRecoveryFormState {
  const PasswordRecoveryFormState({
    required this.available,
    this.busy = false,
    this.result,
  });
  final bool available;
  final bool busy;
  final PasswordRecoveryResult? result;
}

/// Keeps joined server work separate from the current widget's publication.
class PasswordRecoveryController extends Notifier<PasswordRecoveryFormState> {
  PasswordRecoveryFormAuthority? _authority;
  var _revision = 0;

  @override
  PasswordRecoveryFormState build() {
    _revision++;
    _authority = ref.watch(passwordRecoveryAuthorityProvider);
    return PasswordRecoveryFormState(available: _authority?.isCurrent ?? false);
  }

  Future<PasswordRecoveryResult> submit(String password) async {
    final authority = _authority;
    if (state.busy || authority == null || !authority.isCurrent) {
      return PasswordRecoveryResult.unavailable;
    }
    final revision = _revision;
    state = const PasswordRecoveryFormState(available: true, busy: true);
    var outcome = PasswordRecoveryResult.failed;
    try {
      outcome = await authority.submit(password);
      // log-hygiene: ignore _reportRecoveryFailure emits sync.authentication.failed with categorical fields.
    } catch (error) {
      _reportRecoveryFailure(error);
      outcome = authority.isCurrent
          ? PasswordRecoveryResult.failed
          : PasswordRecoveryResult.unavailable;
    }
    if (ref.mounted &&
        revision == _revision &&
        identical(_authority, authority)) {
      state = PasswordRecoveryFormState(
        available: authority.isCurrent,
        result: outcome,
      );
    } else if (ref.mounted &&
        !(_authority?.isCurrent ?? false) &&
        ref.read(deepLinkServiceProvider).ownedAuthCallbacks?.recoveryState ==
            OwnedAuthRecoveryState.ready) {
      // A rebuild during Save could capture no authority. A refused Save may
      // reopen the link without a new recovery state, so capture it again.
      ref.invalidate(passwordRecoveryAuthorityProvider);
    }
    return outcome;
  }

  /// Close is exact and available even when no password authority can be issued.
  Future<bool> dismiss() async {
    if (state.busy) return false;
    final authority = _authority;
    if (authority == null) return false;
    final revision = _revision;
    state = PasswordRecoveryFormState(
      available: authority.isCurrent,
      busy: true,
    );
    try {
      final dismissed = await authority.dismiss();
      if (ref.mounted &&
          revision == _revision &&
          identical(_authority, authority)) {
        state = PasswordRecoveryFormState(
          available: authority.isCurrent,
          result: dismissed ? null : PasswordRecoveryResult.unavailable,
        );
      }
      return dismissed;
      // log-hygiene: ignore _reportRecoveryFailure emits sync.authentication.failed with categorical fields.
    } catch (error) {
      _reportRecoveryFailure(error);
      if (ref.mounted &&
          revision == _revision &&
          identical(_authority, authority)) {
        state = PasswordRecoveryFormState(
          available: authority.isCurrent,
          result: PasswordRecoveryResult.failed,
        );
      }
      return false;
    }
  }
}

final passwordRecoveryControllerProvider =
    NotifierProvider.autoDispose<
      PasswordRecoveryController,
      PasswordRecoveryFormState
    >(PasswordRecoveryController.new);

void _reportRecoveryFailure(Object error) {
  final diagnostic = FailureDiagnostic.authentication(error);
  AppLogger.instance.event(
    diagnostic.authenticationEvent,
    fields: {
      'flow': LogValue.token('password_recovery'),
      ...diagnostic.fields,
      'failureType': LogValue.errorType(error),
    },
  );
}
