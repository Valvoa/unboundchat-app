// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart'
    show AsyncValueExtensions;
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import 'core/errors/exceptions.dart' show AppErrorCode;
import 'services/hermes/hermes_push_coordinator.dart'
    show HermesPushFailureCallback;
import 'services/hermes/hermes_relay_providers.dart';
import 'services/hermes/hermes_relay_reachability.dart';
import 'services/hermes/hermes_relay_session.dart';
import 'services/logging/app_logger.dart';
import 'services/logging/failure_diagnosis.dart' show failureIsClosedDatabase;
import 'services/logging/log_events.dart';
import 'services/logging/log_fields.dart';
import 'services/sync/sync_identity_guard.dart';

/// Returns the shell's failure callback for the legacy push coordinator.
///
/// A failure whose work started on a relay session that has since been
/// replaced restarts nothing; it must not retire the healthy replacement.
/// While the replacement is loading or failed (AsyncLoading/AsyncError), a
/// non-null origin restarts nothing; the coordinator's next retry resolves the
/// session again.
/// A null origin restarts the relay, as does a failure from the published
/// session during its own refresh, which keeps it published as AsyncData.
HermesPushFailureCallback hermesPushFailureHandler({
  required bool Function() isMounted,
  required T Function<T>(ProviderListenable<T>) read,
}) => (error, stackTrace, origin) {
  if (!isMounted()) return;
  if (origin != null &&
      !identical(origin, read(hermesRelaySessionProvider).asData?.value)) {
    return;
  }
  restartHermesRelayAfterFailure(read);
};

/// Returns the shell's reader of its published relay session, the origin a
/// legacy push failure reports. It reads the session the way
/// [hermesPushFailureHandler] compares one, and null once unmounted. Only
/// AsyncData is published: a local route reads before its first await, so one
/// that starts while the session reloads or has failed reports a null origin,
/// and its failure restarts the relay even if a replacement was published
/// meanwhile. A catch-up that starts during a reload reads once the
/// replacement resolves, so it reports the replacement, not null.
Object? Function() hermesRelaySessionReader(
  bool Function() isMounted,
  T Function<T>(ProviderListenable<T>) read,
) =>
    () => isMounted() ? read(hermesRelaySessionProvider).asData?.value : null;

/// Requests replacement of the current relay session after a shell failure.
void restartHermesRelayAfterFailure(
  T Function<T>(ProviderListenable<T>) read,
) => read(hermesRelaySessionRestartProvider)(
  HermesSocketRetireCause.error,
  refresh: true,
);

/// Resume-time Hermes relay catch-up.
///
/// A failed pass on a live session is a relay or network failure that the
/// session's own reconnect backoff already retries. Rebuilding the session for
/// it re-registered every gateway at once, which turned a flaky resume into a
/// reconnect/429 burst. Only a session that shut itself down (identity change,
/// authorization rejection, account deletion) is replaced.
Future<void> synchronizeHermesRelayOnResume({
  required Future<void> Function() synchronize,
  required bool Function() sessionActive,
  required bool Function() isCurrent,
  required void Function() invalidateSession,
}) async {
  try {
    await synchronize();
  } on Object catch (error) {
    if (!isCurrent()) return;
    final ownershipFailure = error is SyncOwnershipException;
    if (!sessionActive() || ownershipFailure) {
      invalidateSession();
      // A stopped session with a closed database is not proof of sign-out:
      // an internal error or a failed partition also closes both. It stays a
      // visible warning; the partition owner reports its own failure.
      if (!ownershipFailure && failureIsClosedDatabase(error)) {
        AppLogger.instance.event(
          LogEvents.syncSchedulerLifecycleDegraded,
          fields: {
            'operation': LogValue.token('hermes_relay_resume'),
            'entityKind': LogValue.token('hermes_relay_session'),
            'reason': LogValue.token('database_closed'),
            'errorCode': LogValue.errorCode(AppErrorCode.syncDatabaseClosed),
            'errorRuntimeType': LogValue.errorType(error),
          },
        );
        return;
      }
      AppLogger.instance.event(
        LogEvents.syncSchedulerLifecycleFailed,
        fields: {
          'operation': LogValue.token('hermes_relay_resume'),
          'entityKind': LogValue.token('hermes_relay_session'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      return;
    }
    AppLogger.instance.event(
      LogEvents.syncSchedulerLifecycleDegraded,
      fields: {
        'operation': LogValue.token('hermes_relay_resume'),
        'entityKind': LogValue.token('hermes_relay_session'),
        'failureClass': LogValue.name(classifyHermesRelayFailure(error)),
      },
    );
  }
}
