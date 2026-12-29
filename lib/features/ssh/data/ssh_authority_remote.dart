// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

/// Opaque encrypted authority row. No SSH address or credential is visible to
/// the server or to this adapter.
final class SshAuthorityRow {
  const SshAuthorityRow({
    required this.revision,
    required this.resetGeneration,
    required this.ciphertext,
    required this.nonce,
  });

  final int revision;
  final int resetGeneration;
  final String ciphertext;
  final String nonce;
}

abstract interface class SshAuthorityRemote {
  Future<SshAuthorityRow?> read(String owner);

  /// Returns false on a compare-and-swap conflict. Callers must not retry a
  /// stale document because that could restore a revoked grant.
  Future<bool> write(
    String owner, {
    required int expectedRevision,
    required SshAuthorityRow next,
  });
}

final class SupabaseSshAuthorityRemote implements SshAuthorityRemote {
  const SupabaseSshAuthorityRemote(
    this._clientReader, {
    this.deadline = InteractionBudgets.network,
  });

  final Duration deadline;

  static int _operationSequence = 0;

  Future<T> _bound<T>(Future<T> Function() operation, String action) async {
    final operationId = ++_operationSequence;
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.agentCapabilityExecutionStarted,
      fields: {
        'name': LogValue.token(action),
        'operationId': LogValue.count(operationId),
      },
    );
    final result = await bounded(
      Future<T>.sync(operation),
      within: deadline,
      onTimeout: LogEvents.performanceBoundedOperationTimedOut,
      fields: {
        'name': LogValue.token(action),
        'operationId': LogValue.count(operationId),
      },
    );
    AppLogger.instance.event(
      LogEvents.agentCapabilityExecutionOk,
      fields: {
        'name': LogValue.token(action),
        'operationId': LogValue.count(operationId),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
        if (result is bool) 'accepted': LogValue.flag(result),
      },
    );
    return result;
  }

  final SupabaseClient Function() _clientReader;

  @override
  Future<SshAuthorityRow?> read(String owner) async {
    final data = await _bound(
      () => _clientReader()
          .from('user_ssh_authority')
          .select('revision,reset_generation,ciphertext,nonce')
          .eq('user_id', owner)
          .maybeSingle(),
      'ssh_authority_read',
    );
    if (data == null) return null;
    final revision = data['revision'];
    final generation = data['reset_generation'];
    final ciphertext = data['ciphertext'];
    final nonce = data['nonce'];
    if (revision is! int ||
        revision < 1 ||
        generation is! int ||
        generation < 0 ||
        ciphertext is! String ||
        nonce is! String) {
      throw const FormatException('Invalid SSH authority row');
    }
    return SshAuthorityRow(
      revision: revision,
      resetGeneration: generation,
      ciphertext: ciphertext,
      nonce: nonce,
    );
  }

  @override
  Future<bool> write(
    String owner, {
    required int expectedRevision,
    required SshAuthorityRow next,
  }) async {
    try {
      return await _bound(
        () => _write(owner, expectedRevision: expectedRevision, next: next),
        'ssh_authority_write',
      );
    } on TimeoutException catch (error, stackTrace) {
      // A committed write can lose its response. Never replay a stale document.
      // If it is still in flight, subsequent writes retain the original CAS.
      final SshAuthorityRow? current;
      try {
        current = await read(owner);
      } catch (reconciliationError) {
        // read() reports reconciliation failure; preserve the mutation's UNKNOWN.
        Error.throwWithStackTrace(error, stackTrace);
      }
      if (current != null &&
          current.revision == next.revision &&
          current.resetGeneration == next.resetGeneration &&
          current.ciphertext == next.ciphertext &&
          current.nonce == next.nonce) {
        AppLogger.instance.event(
          LogEvents.agentCapabilityExecutionOk,
          fields: {
            'name': LogValue.token('ssh_authority_write_reconciled'),
            'expectedRevision': LogValue.count(expectedRevision),
            'revision': LogValue.count(current.revision),
          },
        );
        return true;
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<bool> _write(
    String owner, {
    required int expectedRevision,
    required SshAuthorityRow next,
  }) async {
    if (next.revision != expectedRevision + 1) {
      throw ArgumentError('Invalid SSH authority revision');
    }
    if (expectedRevision == 0) {
      try {
        await _clientReader().from('user_ssh_authority').insert({
          'user_id': owner,
          'reset_generation': next.resetGeneration,
          'revision': next.revision,
          'ciphertext': next.ciphertext,
          'nonce': next.nonce,
        });
        return true;
      } on PostgrestException catch (error) {
        if (error.code == '23505') return false;
        rethrow;
      }
    }
    final rows = await _clientReader()
        .from('user_ssh_authority')
        .update({
          'reset_generation': next.resetGeneration,
          'revision': next.revision,
          'ciphertext': next.ciphertext,
          'nonce': next.nonce,
        })
        .eq('user_id', owner)
        .eq('revision', expectedRevision)
        .select('revision');
    return rows.length == 1;
  }
}
