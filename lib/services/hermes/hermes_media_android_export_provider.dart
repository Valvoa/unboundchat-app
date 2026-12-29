// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/async/bounded.dart';
import '../../core/database/database_provider.dart';
import '../../core/local_data/local_data_identity.dart';
import '../logging/log_events.dart';
import '../security/app_lock_service.dart';
import 'hermes_media_android_export.dart';

final hermesNativeMediaExportProvider =
    FutureProvider<HermesMediaAndroidExport?>((ref) async {
      if (defaultTargetPlatform != TargetPlatform.android) return null;
      final identity = ref.watch(localDataIdentityProvider);
      if (!identity.isAuthenticated ||
          ref.watch(localDataPartitionAccessProvider) !=
              LocalDataPartitionAccess.ready ||
          ref.watch(isAppLockedProvider)) {
        return null;
      }
      final database = ref.watch(databaseProvider);
      if (database.localDataIdentity != identity) {
        throw StateError('Native media export partition mismatch');
      }
      final exporter = HermesMediaAndroidExport(namespace: identity.namespace!);
      ref.onDispose(() {
        final settling = exporter.quiesce();
        runDetachedAction(
          event: LogEvents.storageHermesMediaDegraded,
          action: () => settling,
        );
      });
      await exporter.ready;
      return ref.mounted ? exporter : null;
    });
