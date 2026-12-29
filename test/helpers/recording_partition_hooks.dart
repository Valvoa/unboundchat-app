// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

/// Observes hook boundaries while optionally executing the production hooks.
class RecordingPartitionHooks extends Mock implements LocalDataPartitionHooks {
  RecordingPartitionHooks(this.ref, {this.delegate, this.observe});
  final Ref ref;
  final LocalDataPartitionHooks? delegate;
  final void Function(String)? observe;
  final rebuilt = Completer<void>();

  Future<void> _stage(String name, Future<void> Function()? action) async {
    observe?.call('$name:entered');
    await action?.call();
    observe?.call('$name:done');
  }

  @override
  Future<void> cancelChatStreamingIfActive() =>
      _stage('streams', delegate?.cancelChatStreamingIfActive);
  @override
  Future<void> cancelAgentRunsIfActive() =>
      _stage('runs', delegate?.cancelAgentRunsIfActive);
  @override
  Future<void> quiesceBackupsIfActive() =>
      _stage('backups', delegate?.quiesceBackupsIfActive);
  @override
  Future<void> quiesceSyncIfActive() =>
      _stage('sync', delegate?.quiesceSyncIfActive);
  @override
  Future<void> closeDatabaseIfActive() =>
      _stage('database', delegate?.closeDatabaseIfActive);
  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async {
    if (delegate == null) expect(identity, const LocalDataIdentity.guest());
    await _stage('rebuild', () async {
      if (delegate case final hooks?) {
        await hooks.invalidateAndRebuild(identity);
      } else {
        ref.invalidate(syncAuthProvider);
      }
    });
    if (!rebuilt.isCompleted) rebuilt.complete();
  }
}
