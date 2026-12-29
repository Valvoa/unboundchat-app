// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';

/// Why the current signed-out session can offer the Cloud Sync support row.
enum SyncStoppedAccountFlag { oldBuildWipe }

/// Lives outside the account-scoped graph rebuilt by a Guest cutover.
final syncStoppedAccountFlagProvider =
    NotifierProvider<SyncStoppedAccountFlagNotifier, SyncStoppedAccountFlag?>(
      SyncStoppedAccountFlagNotifier.new,
    );

/// Owns the in-memory wipe result until the next signed-in session.
final class SyncStoppedAccountFlagNotifier
    extends Notifier<SyncStoppedAccountFlag?> {
  StreamSubscription<AuthState>? _authChanges;

  @override
  SyncStoppedAccountFlag? build() {
    ref.onDispose(() {
      unawaited(_authChanges?.cancel());
      _authChanges = null;
    });
    return null;
  }

  /// Records a completed local sign-out under the wipe handler's authority.
  void recordWipedAccountSignOut(GoTrueClient auth) {
    if (!ref.mounted || auth.currentUser != null) return;
    unawaited(_authChanges?.cancel());
    _authChanges = auth.onAuthStateChange.listen(
      (change) {
        if (change.session != null ||
            change.event == AuthChangeEvent.signedIn) {
          state = null;
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        state = null;
        AppLogger.instance.event(
          LogEvents.syncAuthObservationDegraded,
          fields: {'operation': LogValue.token('stopped_account_evidence')},
          error: error,
          stackTrace: stackTrace,
        );
      },
    );
    state = SyncStoppedAccountFlag.oldBuildWipe;
  }
}
