// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../local_data/local_data_identity.dart';
import 'database.dart';

/// Database provider bound immutably to the active local-data identity.
final databaseProvider = Provider<AppDatabase>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final database = AppDatabase(identity: identity);
  ref.onDispose(() {
    unawaited(
      _closeDisposedDatabase(database).catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        AppLogger.instance.event(
          LogEvents.storageDatabaseCloseDegraded,
          fields: {
            'identityKind': LogValue.name(database.localDataIdentity.kind),
          },
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
  });
  return database;
});

Future<void> _closeDisposedDatabase(AppDatabase database) async {
  try {
    await database.close();
  } catch (error) {
    // A failed open has its own report; its close only repeats that error.
    if (!database.hasOpened || identical(error, database.openFailure)) return;
    // Disposal is best-effort only after the partition controller has already
    // awaited the authoritative close. Keep the diagnostic content-free.
    AppLogger.instance.event(
      LogEvents.storageDatabaseCloseDegraded,
      fields: {'identityKind': LogValue.name(database.localDataIdentity.kind)},
      error: error,
    );
  }
}
