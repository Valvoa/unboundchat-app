// SPDX-License-Identifier: MIT
part of 'backup_service.dart';

enum _RestorePortableState {
  freshSanitized,
  rollbackRequested,
  rolledBack,
  sanitizing,
  sanitized,
}

/// Root-owned recovery lineage. None of these fields confers transfer consent.
final class _RestorePortabilityProof {
  const _RestorePortabilityProof.fresh()
    : state = _RestorePortableState.freshSanitized,
      operationId = null,
      priorJournalDigest = null,
      canonicalOwnerDigest = null,
      preimage = null,
      original = null;
  const _RestorePortabilityProof({
    required this.state,
    required this.operationId,
    required this.priorJournalDigest,
    required this.canonicalOwnerDigest,
    required this.preimage,
    this.original,
  });
  final _RestorePortableState state;
  final String? operationId;
  final String? priorJournalDigest;
  final String? canonicalOwnerDigest;
  final DatabaseRestoreFileProof? preimage;
  final DatabaseRestoreFileProof? original;

  String get migrationKey =>
      'b11.portable.v1.${sha256.convert(utf8.encode(jsonEncode([operationId, preimage!.toJson(), priorJournalDigest, canonicalOwnerDigest])))}';

  _RestorePortabilityProof withState(_RestorePortableState next) =>
      _RestorePortabilityProof(
        state: next,
        operationId: operationId,
        priorJournalDigest: priorJournalDigest,
        canonicalOwnerDigest: canonicalOwnerDigest,
        preimage: preimage,
        original: original,
      );

  Map<String, Object?> toJson() => {
    'state': state.name,
    if (operationId != null) 'operationId': operationId,
    if (priorJournalDigest != null) 'priorJournalDigest': priorJournalDigest,
    if (canonicalOwnerDigest != null)
      'canonicalOwnerDigest': canonicalOwnerDigest,
    if (preimage != null) 'preimage': preimage!.toJson(),
    if (original != null) 'original': original!.toJson(),
  };

  factory _RestorePortabilityProof.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('Missing portability proof');
    }
    final state = _RestorePortableState.values
        .where((item) => item.name == value['state'])
        .firstOrNull;
    if (state == _RestorePortableState.freshSanitized && value.length == 1) {
      return const _RestorePortabilityProof.fresh();
    }
    const keys = {
      'state',
      'operationId',
      'priorJournalDigest',
      'canonicalOwnerDigest',
      'preimage',
      'original',
    };
    if (state == null ||
        state == _RestorePortableState.freshSanitized ||
        value.keys.any((key) => !keys.contains(key)) ||
        value['operationId'] is! String ||
        !RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ).hasMatch(value['operationId'] as String) ||
        ['priorJournalDigest', 'canonicalOwnerDigest'].any(
          (key) =>
              value[key] is! String ||
              !RegExp(r'^[0-9a-f]{64}$').hasMatch(value[key] as String),
        )) {
      throw const FormatException('Invalid portability ownership proof');
    }
    final original = value.containsKey('original')
        ? DatabaseRestoreFileProof.fromJson(value['original'])
        : null;
    if ((state == _RestorePortableState.rollbackRequested ||
            state == _RestorePortableState.rolledBack) &&
        (original == null || original.lowerJournalSequence == null)) {
      throw const FormatException('Missing original rollback proof');
    }
    if ((state == _RestorePortableState.sanitizing ||
            state == _RestorePortableState.sanitized) &&
        original != null) {
      throw const FormatException(
        'Sanitizer journal contains unrelated original proof',
      );
    }
    return _RestorePortabilityProof(
      state: state,
      operationId: value['operationId'] as String,
      priorJournalDigest: value['priorJournalDigest'] as String,
      canonicalOwnerDigest: value['canonicalOwnerDigest'] as String,
      preimage: DatabaseRestoreFileProof.fromJson(value['preimage']),
      original: original,
    );
  }
}
