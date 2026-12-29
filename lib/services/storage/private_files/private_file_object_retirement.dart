// SPDX-License-Identifier: MIT
part of 'private_file_manifest.dart';

/// Exact single-use transaction admission. It cannot be constructed outside
/// this manifest library, used by another native capability, or escaped from
/// the owning database transaction's actual Zone.
final class PrivateFileUnlinkAdmission {
  PrivateFileUnlinkAdmission._(this._manifest, this._native);
  final PrivateFileManifest _manifest;
  final PrivateFileOwnedUnlink _native;
  bool _active = true;

  /// Refuses escaped, foreign or retired transaction/native ownership.
  void requireCurrent(PrivateFileOwnedUnlink native) {
    _manifest.owner.requirePublicationAdmission();
    if (!_active ||
        !identical(native, _native) ||
        !identical(Zone.current[_manifest._unlinkZoneKey], this)) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
  }
}

final class _ObjectRetirementData {
  const _ObjectRetirementData(this.owner, this.operation, this.target);
  final String owner;
  final String operation;
  final PrivateFileTarget target;
  String encode() => jsonEncode({
    'version': 1,
    'owner': owner,
    'operation': operation,
    'object': [
      target.binding.objectId,
      target.binding.revision,
      target.binding.logicalLength,
      target.proof!.logicalSha256,
      target.proof!.ciphertextSha256,
      target.proof!.ciphertextLength,
      target.formatVersion,
      target.keyId,
    ],
  });
  static _ObjectRetirementData decode(
    String raw,
    PrivateFileOperationOwner owner,
  ) {
    if (raw.length > 8192 || utf8.encode(raw).length > 8192) {
      throw const FormatException('Object retirement receipt too large');
    }
    final d = jsonDecode(raw);
    if (d is! Map<String, dynamic> ||
        d.length != 4 ||
        d['version'] != 1 ||
        d['owner'] != owner.namespace ||
        d['operation'] is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(d['operation'] as String)) {
      throw const FormatException('Object retirement receipt invalid');
    }
    final o = d['object'];
    final hash = RegExp(r'^[0-9a-f]{64}$');
    if (o is! List ||
        o.length != 8 ||
        o[0] is! String ||
        o[1] is! int ||
        o[2] is! int ||
        o[3] is! String ||
        o[4] is! String ||
        (o[3] as String).length != 64 ||
        (o[4] as String).length != 64 ||
        !hash.hasMatch(o[3] as String) ||
        !hash.hasMatch(o[4] as String) ||
        o[5] is! int ||
        (o[5] as int) < 128 ||
        o[6] != 1 ||
        o[7] != 1) {
      throw const FormatException('Object retirement binding invalid');
    }
    PrivateFileLocator.fromReferenceId(d['operation'] as String);
    return _ObjectRetirementData(
      owner.namespace,
      d['operation'] as String,
      PrivateFileTarget(
        PrivateFileBinding(
          owner: owner.identity,
          objectId: o[0] as String,
          revision: o[1] as int,
          logicalLength: o[2] as int,
        ),
        PrivateFileProof(
          logicalSha256: o[3] as String,
          ciphertextSha256: o[4] as String,
          ciphertextLength: o[5] as int,
        ),
        formatVersion: 1,
        keyId: 1,
      ),
    );
  }
}

/// Authenticated original SQL cleanup journal. It carries no ambient path or
/// account permission and cannot be constructed by a feature/native caller.
final class PrivateFileObjectRetirement {
  PrivateFileObjectRetirement._(
    this._manifest,
    this._generation,
    this.operationId,
    this.target,
  );
  final PrivateFileManifest _manifest;
  final int _generation;
  final String operationId;
  final PrivateFileTarget target;
}

final class _CompositeRetirementPool {
  const _CompositeRetirementPool(this.consumers, this.operation, this.data);
  final List<String> consumers;
  final QueryRow operation;
  final _ObjectRetirementData data;
  String get cleanup => operation.read<String>('operation_id');
}

/// Bounded composite recovery preserves the original eight consumer slots.
/// JSON lists identify candidates only; SQL kind/nonce/target/lease evidence
/// must agree before a list can authorize any marker change or physical work.
extension PrivateFileObjectRetirements on PrivateFileManifest {
  /// Read-only recovery inventory. SQL-only consumers, unknown shapes, omitted
  /// IDs and future operation/lease kinds never grant cleanup authority.
  Future<List<PrivateFileConsumerLease>> _pendingConsumers() async {
    final raw = await _readBootstrap();
    final allIds = _bootstrapIds(raw);
    final composite = _isComposite(raw) ? await _compositePool(raw!) : null;
    final ids = composite?.consumers ?? allIds;
    final pending = await _rows(
      "SELECT operation_id,kind FROM private_file_operations WHERE owner_namespace = ? AND phase NOT IN ('done','aborted') LIMIT 9",
      [owner.namespace],
    );
    final nonClosedConsumers = await _rows(
      "SELECT operation_id FROM private_file_leases WHERE owner_namespace = ? AND kind = 'consumer' AND state != 'closed' LIMIT 9",
      [owner.namespace],
    );
    final isV2 =
        raw != null &&
        const [2, 4].contains((jsonDecode(raw) as Map)['version']);
    if (!isV2) {
      if (nonClosedConsumers.isNotEmpty ||
          pending.any(
            (row) => PrivateFileManifest._consumerKinds.contains(
              row.read<String>('kind'),
            ),
          )) {
        throw StateError('Private file consumer bootstrap missing');
      }
      return [];
    }
    if (nonClosedConsumers.any(
          (row) => !ids.contains(row.read<String>('operation_id')),
        ) ||
        pending.any(
          (row) =>
              (row.read<String>('operation_id') != composite?.cleanup &&
              (!ids.contains(row.read<String>('operation_id')) ||
                  !PrivateFileManifest._consumerKinds.contains(
                    row.read<String>('kind'),
                  ))),
        )) {
      throw StateError('Private file consumer journals disagree');
    }
    final result = <PrivateFileConsumerLease>[];
    final usedSlots = <int>{};
    for (final id in ids) {
      final rows = await _rows(
        "SELECT l.*,o.kind AS operation_kind,o.phase AS operation_phase,o.process_nonce AS operation_nonce,o.graph_generation AS operation_generation,b.logical_length FROM private_file_operations o JOIN private_file_leases l ON l.owner_namespace = o.owner_namespace AND l.operation_id = o.operation_id AND l.object_id = o.target_object_id AND l.revision = o.target_revision JOIN private_file_objects b ON b.owner_namespace = l.owner_namespace AND b.object_id = l.object_id AND b.revision = l.revision WHERE o.owner_namespace = ? AND o.operation_id = ? AND l.kind = 'consumer' LIMIT 2",
        [owner.namespace, id],
      );
      if (rows.length != 1) {
        throw StateError('Private file consumer SQL ownership missing');
      }
      final row = rows.single;
      final kind = row.read<String>('operation_kind');
      if (!PrivateFileManifest._consumerKinds.contains(kind) ||
          row.read<String>('operation_nonce') !=
              row.read<String>('process_nonce') ||
          row.read<int>('operation_generation') !=
              row.read<int>('graph_generation') ||
          !const [
            'planned',
            'active',
            'revoked',
            'cleanupPending',
            'closed',
          ].contains(row.read<String>('state')) ||
          !const [
            'planned',
            'committed',
            'deletePending',
            'done',
          ].contains(row.read<String>('operation_phase'))) {
        throw StateError('Private file consumer operation invalid');
      }
      final match = RegExp(
        r'^consumer_([0-7])_([A-Za-z0-9_-]{1,96})$',
      ).firstMatch(row.read<String>('lease_id'));
      if (match == null ||
          match.group(2) != id ||
          !usedSlots.add(int.parse(match.group(1)!))) {
        throw StateError('Private file consumer slot invalid');
      }
      result.add(
        PrivateFileConsumerLease(
          operationId: id,
          leaseId: row.read<String>('lease_id'),
          slot: int.parse(match.group(1)!),
          kind: kind,
          processNonce: row.read<String>('process_nonce'),
          generation: row.read<int>('graph_generation'),
          state: row.read<String>('state'),
          binding: PrivateFileBinding(
            owner: owner.identity,
            objectId: row.read<String>('object_id'),
            revision: row.read<int>('revision'),
            logicalLength: row.read<int>('logical_length'),
          ),
        ),
      );
    }
    return result;
  }

  bool _isComposite(String? raw) {
    if (raw == null) {
      return false;
    }
    _bootstrapIds(raw);
    return (jsonDecode(raw) as Map<String, dynamic>)['version'] == 4;
  }

  String _compositeBootstrap(List<String> consumers, String cleanup) {
    if (consumers.length > PrivateFileManifest.maximumConsumerLeases ||
        consumers.contains(cleanup)) {
      throw StateError('Composite retirement pool invalid');
    }
    final result = jsonEncode({
      'version': 4,
      'owner': owner.namespace,
      'operations': [...consumers, cleanup]..sort(),
    });
    _bootstrapIds(result);
    return result;
  }

  Future<void> _removeCompositeBootstrap(String raw, String id) async {
    final pool = await _compositePool(raw);
    await _pendingConsumers();
    if (id == pool.cleanup) {
      if (pool.operation.read<String>('phase') != 'done') {
        throw StateError('Native retirement still owns composite bootstrap');
      }
      if (pool.consumers.isEmpty) {
        await _clearBootstrap();
      } else {
        await _writeBootstrap(_consumerBootstrap(pool.consumers));
      }
      return;
    }
    if (!pool.consumers.contains(id)) {
      throw StateError('Composite consumer changed');
    }
    final row = await _operation(id);
    if (row.read<String>('phase') != 'done') {
      throw StateError('Composite consumer still pending');
    }
    final leases = await _rows(
      "SELECT state FROM private_file_leases WHERE owner_namespace=? AND operation_id=? AND kind='consumer' LIMIT 2",
      [owner.namespace, id],
    );
    if (leases.length != 1 || leases.single.read<String>('state') != 'closed') {
      throw StateError('Composite consumer retirement not proven');
    }
    await _writeBootstrap(
      _compositeBootstrap([
        for (final consumer in pool.consumers)
          if (consumer != id) consumer,
      ], pool.cleanup),
    );
  }

  Future<_CompositeRetirementPool> _compositePool(String raw) async {
    if (!_isComposite(raw)) {
      throw StateError('Composite bootstrap required');
    }
    final ids = _bootstrapIds(raw);
    final consumers = <String>[];
    QueryRow? cleanup;
    _ObjectRetirementData? data;
    for (final id in ids) {
      final rows = await _rows(
        'SELECT * FROM private_file_operations WHERE owner_namespace=? AND operation_id=? '
        'AND (expected_references_json IS NULL OR '
        '(length(expected_references_json)<=8192 AND length(CAST(expected_references_json AS BLOB))<=8192))',
        [owner.namespace, id],
      );
      if (rows.length != 1) {
        throw StateError('Composite SQL owner missing');
      }
      final row = rows.single;
      final kind = row.read<String>('kind');
      if (PrivateFileManifest._consumerKinds.contains(kind)) {
        consumers.add(id);
      } else if (kind == 'objectRetirement' && cleanup == null) {
        cleanup = row;
        data = _ObjectRetirementData.decode(
          row.read<String>('expected_references_json'),
          owner,
        );
        await _validateObjectRetirement(row, data);
      } else {
        throw StateError('Composite SQL kind invalid');
      }
    }
    if (cleanup == null ||
        data == null ||
        consumers.length > PrivateFileManifest.maximumConsumerLeases) {
      throw StateError('Composite cleanup owner missing');
    }
    final pending = await _rows(
      "SELECT operation_id FROM private_file_operations WHERE owner_namespace=? AND phase NOT IN ('done','aborted') LIMIT 10",
      [owner.namespace],
    );
    final leases = await _rows(
      "SELECT operation_id FROM private_file_leases WHERE owner_namespace=? AND state!='closed' LIMIT 10",
      [owner.namespace],
    );
    if (pending.any((r) => !ids.contains(r.read<String>('operation_id'))) ||
        leases.any((r) => !ids.contains(r.read<String>('operation_id')))) {
      throw StateError('Composite pool omits owned work');
    }
    return _CompositeRetirementPool(
      List.unmodifiable(consumers),
      cleanup,
      data,
    );
  }

  Future<void> _validateObjectRetirement(
    QueryRow operation,
    _ObjectRetirementData data,
  ) async {
    final b = data.target.binding;
    final phase = operation.read<String>('phase');
    if (operation.read<String>('kind') != 'objectRetirement' ||
        operation.read<String>('operation_id') != data.operation ||
        operation.read<String>('target_object_id') != b.objectId ||
        operation.read<int>('target_revision') != b.revision ||
        operation.readNullable<String>('reference_id') != null ||
        operation.readNullable<int>('expected_reference_version') != null ||
        operation.readNullable<String>('source_locator') != null ||
        operation.readNullable<String>('source_fingerprint') !=
            crypto.sha256.convert(utf8.encode(data.encode())).toString() ||
        !const ['deletePending', 'done'].contains(phase)) {
      throw StateError('Object retirement SQL binding invalid');
    }
    final objects = await _rows(
      'SELECT * FROM private_file_objects WHERE owner_namespace=? AND object_id=? AND revision=?',
      [owner.namespace, b.objectId, b.revision],
    );
    if (objects.length != 1 ||
        objects.single.read<String>('state') !=
            (phase == 'done' ? 'deleted' : 'deletePending') ||
        !_sameRetirementTarget(_target(objects.single), data.target)) {
      throw StateError('Object retirement original target changed');
    }
    final rows = await _rows(
      'SELECT * FROM private_file_leases WHERE owner_namespace=? AND operation_id=? AND kind=\'producer\' LIMIT 2',
      [owner.namespace, data.operation],
    );
    if (rows.length != 1) {
      throw StateError('Object retirement producer missing');
    }
    final lease = rows.single;
    if (lease.read<String>('lease_id') != 'producer_${data.operation}' ||
        lease.read<String>('object_id') != b.objectId ||
        lease.read<int>('revision') != b.revision ||
        lease.read<String>('process_nonce') !=
            operation.read<String>('process_nonce') ||
        lease.read<int>('graph_generation') !=
            operation.read<int>('graph_generation') ||
        lease.read<String>('state') !=
            (phase == 'done' ? 'closed' : 'active')) {
      throw StateError('Object retirement producer disagrees');
    }
  }

  bool _sameRetirementTarget(PrivateFileTarget a, PrivateFileTarget b) =>
      a.binding.owner == b.binding.owner &&
      a.binding.objectId == b.binding.objectId &&
      a.binding.revision == b.binding.revision &&
      a.binding.logicalLength == b.binding.logicalLength &&
      a.formatVersion == b.formatVersion &&
      a.keyId == b.keyId &&
      a.proof?.logicalSha256 == b.proof?.logicalSha256 &&
      a.proof?.ciphertextSha256 == b.proof?.ciphertextSha256 &&
      a.proof?.ciphertextLength == b.proof?.ciphertextLength;

  /// Admits one exact deletion debt without borrowing or stopping unrelated v2
  /// consumers. A failed dual-store prewrite remains v4 debt; it is never v1
  /// orphan cleanup and cannot drop the old pool.
  Future<PrivateFileObjectRetirement> beginObjectRetirement(
    String operationId,
    PrivateFileBinding binding,
  ) => _run(() async {
    owner.requirePublicationAdmission();
    PrivateFileLocator.fromReferenceId(operationId);
    if (operationId.length > 96) {
      throw StateError('Retirement operation ID too large');
    }
    if (binding.owner != owner.identity) {
      throw StateError('Retirement owner changed');
    }
    final raw = await _readBootstrap();
    if (_isComposite(raw)) {
      final pool = await _compositePool(raw!);
      final row = pool.operation;
      if (pool.cleanup != operationId ||
          row.read<String>('phase') != 'deletePending' ||
          row.read<String>('process_nonce') != owner.processNonce ||
          row.read<int>('graph_generation') != owner.generation ||
          pool.data.target.binding.objectId != binding.objectId ||
          pool.data.target.binding.revision != binding.revision ||
          pool.data.target.binding.logicalLength != binding.logicalLength) {
        throw StateError('Another object retirement owns cleanup');
      }
      return PrivateFileObjectRetirement._(
        this,
        owner.generation,
        operationId,
        pool.data.target,
      );
    }
    final consumers = await pendingConsumers();
    if (raw != null && (jsonDecode(raw) as Map)['version'] != 2) {
      throw StateError('Private file recovery required');
    }
    final pending = await _rows(
      "SELECT operation_id,kind FROM private_file_operations WHERE owner_namespace=? AND phase NOT IN ('done','aborted') LIMIT 9",
      [owner.namespace],
    );
    if (pending.any(
      (r) => !consumers.any(
        (c) => c.operationId == r.read<String>('operation_id'),
      ),
    )) {
      throw StateError('Retirement cannot omit another original journal');
    }
    final targetRows = await _rows(
      "SELECT * FROM private_file_objects WHERE owner_namespace=? AND object_id=? AND revision=? AND logical_length=? AND state='deletePending'",
      [
        owner.namespace,
        binding.objectId,
        binding.revision,
        binding.logicalLength,
      ],
    );
    if (targetRows.length != 1) {
      throw StateError('Retirement target unavailable');
    }
    final target = _target(targetRows.single);
    final data = _ObjectRetirementData.decode(
      _ObjectRetirementData(owner.namespace, operationId, target).encode(),
      owner,
    );
    await _requireNoRetirementAliases(binding, null);
    final witnesses = await _rows(
      "SELECT r.* FROM private_file_references r JOIN private_file_operations o ON o.owner_namespace=r.owner_namespace AND o.reference_id=r.reference_id AND o.expected_reference_version=r.reference_version WHERE r.owner_namespace=? AND r.storage_kind='retired' AND o.kind='referenceRetirement' AND o.phase='done' AND o.target_object_id=? AND o.target_revision=? LIMIT 1",
      [owner.namespace, binding.objectId, binding.revision],
    );
    if (witnesses.length != 1) {
      throw StateError('Retirement logical witness missing');
    }
    await _validateRetiredReference(witnesses.single);
    final ids = [for (final c in consumers) c.operationId];
    await _writeBootstrap(_compositeBootstrap(ids, operationId));
    owner.requirePublicationAdmission();
    await _transaction(() async {
      await _requireNoRetirementAliases(binding, null);
      final actual = await _rows(
        "SELECT * FROM private_file_objects WHERE owner_namespace=? AND object_id=? AND revision=? AND state='deletePending'",
        [owner.namespace, binding.objectId, binding.revision],
      );
      if (actual.length != 1 ||
          !_sameRetirementTarget(_target(actual.single), target)) {
        throw StateError('Retirement target changed');
      }
      await _statement(
        'INSERT INTO private_file_operations(owner_namespace,operation_id,process_nonce,graph_generation,kind,phase,target_object_id,target_revision,expected_references_json,source_fingerprint) '
        "VALUES(?,?,?,?,'objectRetirement','deletePending',?,?,?,?)",
        [
          owner.namespace,
          operationId,
          owner.processNonce,
          owner.generation,
          binding.objectId,
          binding.revision,
          data.encode(),
          crypto.sha256.convert(utf8.encode(data.encode())).toString(),
        ],
      );
      await _statement(
        'INSERT INTO private_file_leases(owner_namespace,lease_id,operation_id,object_id,revision,process_nonce,graph_generation,kind,state) '
        "VALUES(?,?,?,?,?,?,?,'producer','active')",
        [
          owner.namespace,
          'producer_$operationId',
          operationId,
          binding.objectId,
          binding.revision,
          owner.processNonce,
          owner.generation,
        ],
      );
      owner.requirePublicationAdmission();
    });
    return PrivateFileObjectRetirement._(
      this,
      owner.generation,
      operationId,
      target,
    );
  });

  Future<void> _requireNoRetirementAliases(
    PrivateFileBinding b,
    String? ownOperation,
  ) async {
    final rows = await _rows(
      'SELECT '
      'EXISTS(SELECT 1 FROM private_file_references WHERE owner_namespace=? AND object_id=? AND revision=?) refs,'
      "EXISTS(SELECT 1 FROM private_file_leases WHERE owner_namespace=? AND object_id=? AND revision=? AND state!='closed' AND (? IS NULL OR operation_id!=?)) leases",
      [
        owner.namespace,
        b.objectId,
        b.revision,
        owner.namespace,
        b.objectId,
        b.revision,
        ownOperation,
        ownOperation,
      ],
    );
    if (rows.single.read<int>('refs') != 0 ||
        rows.single.read<int>('leases') != 0) {
      throw StateError('Retirement target still has aliases or native leases');
    }
  }

  /// Physical dispatch is inside the exact original SQL write transaction.
  /// Only the actual native operation can settle it. An unknown SQL ACK leaves
  /// the durable journal; recovery must reread it, never infer unused bytes.
  Future<void> finishObjectRetirement(
    PrivateFileObjectRetirement captured,
    PrivateFileOwnedUnlink native,
  ) => _run(() async {
    owner.requirePublicationAdmission();
    if (!identical(captured._manifest, this) ||
        captured._generation != owner.generation) {
      throw StateError('Retirement capture owner changed');
    }
    final raw = await _readBootstrap();
    if (raw == null) {
      throw StateError('Retirement bootstrap missing');
    }
    final pool = await _compositePool(raw);
    if (pool.cleanup != captured.operationId ||
        !_sameRetirementTarget(pool.data.target, captured.target)) {
      throw StateError('Retirement original capture changed');
    }
    native.requireBinding(
      owner,
      captured.operationId,
      captured.target.binding,
      captured.target.proof!,
    );
    var nativeRetired = false;
    try {
      await _transaction(() async {
        final row = await _operation(captured.operationId);
        await _validateObjectRetirement(row, pool.data);
        if (row.read<String>('phase') != 'deletePending') {
          throw StateError('Retirement already terminal');
        }
        await _requireNoRetirementAliases(
          captured.target.binding,
          captured.operationId,
        );
        final admission = PrivateFileUnlinkAdmission._(this, native);
        try {
          await runZoned(
            () => native.unlink(admission),
            zoneValues: {_unlinkZoneKey: admission},
          );
          nativeRetired = true;
        } finally {
          admission._active = false;
        }
        owner.requirePublicationAdmission();
        final object = await _update(
          "UPDATE private_file_objects SET state='deleted',updated_at=unixepoch() WHERE owner_namespace=? AND object_id=? AND revision=? AND logical_length=? AND state='deletePending'",
          [
            owner.namespace,
            captured.target.binding.objectId,
            captured.target.binding.revision,
            captured.target.binding.logicalLength,
          ],
        );
        final lease = await _update(
          "UPDATE private_file_leases SET state='closed' WHERE owner_namespace=? AND lease_id=? AND operation_id=? AND process_nonce=? AND graph_generation=? AND kind='producer' AND state='active'",
          [
            owner.namespace,
            'producer_${captured.operationId}',
            captured.operationId,
            owner.processNonce,
            owner.generation,
          ],
        );
        final operation = await _update(
          "UPDATE private_file_operations SET phase='done' WHERE owner_namespace=? AND operation_id=? AND process_nonce=? AND graph_generation=? AND phase='deletePending'",
          [
            owner.namespace,
            captured.operationId,
            owner.processNonce,
            owner.generation,
          ],
        );
        if (object != 1 || lease != 1 || operation != 1) {
          throw StateError('Retirement result CAS changed');
        }
      });
    } catch (error, stackTrace) {
      if (!nativeRetired) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      // A lost commit ACK is resolved only from the original owning DB tuple
      // AND this invocation's actual joined native delete/guard-close result.
      // Rollback, readback failure or unproved native settlement retains v4.
      final actualRaw = await _readBootstrap();
      final actual = actualRaw == null ? null : await _compositePool(actualRaw);
      if (!nativeRetired ||
          actual == null ||
          actual.cleanup != captured.operationId ||
          actual.operation.read<String>('phase') != 'done' ||
          actual.operation.read<String>('process_nonce') !=
              owner.processNonce ||
          actual.operation.read<int>('graph_generation') != owner.generation ||
          !_sameRetirementTarget(actual.data.target, captured.target)) {
        Error.throwWithStackTrace(error, stackTrace);
      }
    }
    await _removeBootstrap(captured.operationId);
  });

  /// Current cleanup admission can only adopt a prior journal after the exact
  /// original permanent guard was acquired by the native layer. The caller may
  /// supply no boolean/timestamp/PID proof; this slice retains unknown old
  /// cleanup as debt until its actual native proof is available.
  Future<PrivateFileObjectRetirement?> pendingObjectRetirement() =>
      _run(() async {
        final raw = await _readBootstrap();
        if (!_isComposite(raw)) {
          return null;
        }
        final pool = await _compositePool(raw!);
        if (pool.operation.read<String>('phase') == 'done') {
          await _removeBootstrap(pool.cleanup);
          return null;
        }
        // This is a capture only. An old nonce still requires the exact native
        // authenticated guard before adoption or physical transaction dispatch.
        return PrivateFileObjectRetirement._(
          this,
          owner.generation,
          pool.cleanup,
          pool.data.target,
        );
      });

  /// Restart adoption uses the actual already-acquired permanent target guard
  /// and authenticated original descriptor, never an age or caller predicate.
  /// Closed historical leases are immutable; only the exact active cleanup
  /// producer is adopted, with its observed old nonce/generation CAS.
  Future<void> adoptObjectRetirement(
    PrivateFileObjectRetirement captured,
    PrivateFileOwnedUnlink native,
  ) => _run(() async {
    owner.requirePublicationAdmission();
    if (!identical(captured._manifest, this) ||
        captured._generation != owner.generation) {
      throw StateError('Retirement recovery owner changed');
    }
    final raw = await _readBootstrap();
    if (raw == null) {
      throw StateError('Retirement recovery bootstrap missing');
    }
    final pool = await _compositePool(raw);
    if (pool.cleanup != captured.operationId ||
        !_sameRetirementTarget(pool.data.target, captured.target) ||
        pool.operation.read<String>('phase') != 'deletePending') {
      throw StateError('Retirement recovery capture changed');
    }
    native.requireBinding(
      owner,
      captured.operationId,
      captured.target.binding,
      captured.target.proof!,
    );
    final oldNonce = pool.operation.read<String>('process_nonce');
    final oldGeneration = pool.operation.read<int>('graph_generation');
    if (oldNonce == owner.processNonce && oldGeneration == owner.generation) {
      return;
    }
    await _transaction(() async {
      await _requireNoRetirementAliases(
        captured.target.binding,
        captured.operationId,
      );
      final lease = await _update(
        "UPDATE private_file_leases SET process_nonce=?,graph_generation=? WHERE owner_namespace=? AND lease_id=? AND operation_id=? AND process_nonce=? AND graph_generation=? AND kind='producer' AND state='active'",
        [
          owner.processNonce,
          owner.generation,
          owner.namespace,
          'producer_${captured.operationId}',
          captured.operationId,
          oldNonce,
          oldGeneration,
        ],
      );
      final operation = await _update(
        "UPDATE private_file_operations SET process_nonce=?,graph_generation=? WHERE owner_namespace=? AND operation_id=? AND process_nonce=? AND graph_generation=? AND kind='objectRetirement' AND phase='deletePending'",
        [
          owner.processNonce,
          owner.generation,
          owner.namespace,
          captured.operationId,
          oldNonce,
          oldGeneration,
        ],
      );
      owner.requirePublicationAdmission();
      if (lease != 1 || operation != 1) {
        throw StateError('Retirement recovery CAS changed');
      }
    });
  });

  /// Bounded immutable object-PK page, never an alias-ID array in secure JSON.
  Future<List<PrivateFileBinding>> retirementTargets({
    String? objectCursor,
    int? revisionCursor,
  }) => _run(() async {
    if ((objectCursor == null) != (revisionCursor == null)) {
      throw StateError('Retirement cursor invalid');
    }
    final rows = await _rows(
      "SELECT * FROM private_file_objects WHERE owner_namespace=? AND state='deletePending' AND (? IS NULL OR object_id>? OR (object_id=? AND revision>?)) ORDER BY object_id,revision LIMIT 128",
      [
        owner.namespace,
        objectCursor,
        objectCursor,
        objectCursor,
        revisionCursor,
      ],
    );
    return List.unmodifiable([for (final r in rows) _target(r).binding]);
  });
}
