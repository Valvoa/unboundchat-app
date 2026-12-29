// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/local_data/partition_write_admission.dart';
import '../../domain/repositories/message_repository.dart';
import '../repositories/message_repository_impl.dart';

/// Existing message-load diagnostic used by the shared visible error view.
const uiBlockStateLoadFailedEvent = LogEvents.chatMessageListLoadFailed;

/// One ordered writer for the exact database and account graph, never a global cache.
final uiBlockStateWriterProvider = Provider<UiBlockStateWriter>((ref) {
  final db = ref.watch(databaseProvider);
  final identity = ref.watch(localDataIdentityProvider);
  final access = ref.watch(localDataPartitionAccessProvider);
  final barrier = ref.watch(localDataWorkAdmissionBarrierProvider);
  final admission = PartitionWriteAdmission(
    identity: identity,
    barrier: barrier,
  );
  final writer = UiBlockStateWriter(
    MessageRepositoryImpl(db),
    isCurrent: () =>
        ref.mounted &&
        access == LocalDataPartitionAccess.ready &&
        ref.read(localDataIdentityProvider) == identity &&
        identical(ref.read(databaseProvider), db) &&
        ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready &&
        barrier.isCurrentGeneration(identity, admission.generation!),
    admit: (action) => admission.run(action),
  );
  ref.onDispose(writer.dispose);
  return writer;
});

/// No row cache survives scroll recycling; reads join earlier pending writes.
final uiBlockStateProvider = FutureProvider.autoDispose.family<Message?, int>((
  ref,
  id,
) {
  return ref.watch(uiBlockStateWriterProvider).load(id);
});

/// Debounces edits while preserving order through clears and fresh-widget loads.
class UiBlockStateWriter {
  UiBlockStateWriter(
    this.repository, {
    required this.isCurrent,
    required this.admit,
  });

  final MessageRepository repository;
  final bool Function() isCurrent;
  final Future<void> Function(Future<void> Function()) admit;
  final _pending = <(int, String), (int, Map<String, dynamic>?)>{};
  final _latest = <(int, String), int>{};
  int _sequence = 0;
  Timer? _timer;
  Future<void> _tail = Future.value();
  bool _disposed = false;
  bool get current => !_disposed && isCurrent();

  void save(int id, String key, Map<String, dynamic>? value) {
    if (!current) return;
    final sequence = ++_sequence;
    _latest[(id, key)] = sequence;
    _pending[(id, key)] = (sequence, value);
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 400), () {
      unawaited(flush());
    });
  }

  Future<Message?> load(int id) async {
    await flush();
    if (!current) return null;
    Message? row;
    try {
      await admit(() async {
        if (current) row = await repository.getMessage(id);
      });
    } catch (error) {
      // The shared error view reports this category without exposing SQL values.
      throw StateError('Local UI draft load failed');
    }
    return current && row?.isDeleted == false ? row : null;
  }

  Future<void> flush() {
    _timer?.cancel();
    final batch = Map.of(_pending);
    _pending.clear();
    final operation = _tail
        .then((_) async {
          if (!current) return;
          for (final entry in batch.entries) {
            if (!current) return;
            await admit(
              () => repository.updateUiBlockState(
                entry.key.$1,
                entry.key.$2,
                entry.value.$2,
                isCurrent: () => current,
              ),
            );
            if (_latest[entry.key] == entry.value.$1) _latest.remove(entry.key);
          }
        })
        .catchError((Object error, StackTrace stack) {
          if (current) {
            // Newer edits (including a successful-send clear) always win.
            for (final entry in batch.entries) {
              if (_latest[entry.key] == entry.value.$1) {
                _pending.putIfAbsent(entry.key, () => entry.value);
              }
            }
          }
          throw StateError('Local UI draft storage failed');
        });
    _tail = operation.catchError((Object error, StackTrace stack) {
      // Report only a fixed category: storage errors may embed private SQL data.
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: StateError('Local UI draft storage failed'),
          library: 'ui_block_state',
        ),
      );
    });
    return operation;
  }

  void dispose() {
    _disposed = true;
    _latest.clear();
    _timer?.cancel();
    _pending.clear();
  }
}
