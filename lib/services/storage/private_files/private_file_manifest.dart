// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:crypto/crypto.dart' as crypto;

import '../../../core/database/database.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/storage/private_file_store.dart';
import '../secure_storage_service.dart';
import 'private_file_operations.dart';
import 'private_file_native_io.dart';

part 'private_file_migration.dart';
part 'private_file_locator.dart';
part 'private_file_workspace_publication.dart';
part 'private_file_workspace_snapshot.dart';
part 'private_file_retirement.dart';
part 'private_file_object_retirement.dart';

/// A pending bootstrap without a DB row is deliberately visible: a crash or DB
/// replacement may have separated the journals. It never authorizes cleanup.
final class PrivateFilePendingOperation {
  const PrivateFilePendingOperation(this.operationId, this.phase, {this.kind});
  final String operationId;
  final String? phase;
  final String? kind;
}

/// The journal target is read from SQLCipher, never from a file name.
final class PrivateFileTarget {
  const PrivateFileTarget(
    this.binding,
    this.proof, {
    required this.formatVersion,
    required this.keyId,
  });
  final PrivateFileBinding binding;
  final PrivateFileProof? proof;
  final int formatVersion;
  final int keyId;
}

/// Exact current consumer tuple, never authority borrowed from publication.
final class PrivateFileConsumerLease {
  const PrivateFileConsumerLease({
    required this.operationId,
    required this.leaseId,
    required this.slot,
    required this.binding,
    required this.kind,
    required this.processNonce,
    required this.generation,
    required this.state,
  });
  final String operationId;
  final String leaseId;
  final int slot;
  final PrivateFileBinding binding;
  final String kind;
  final String processNonce;
  final int generation;
  final String state;
}

/// Inactive SQLCipher manifest and durable journal primitives. The typed
/// migration/publication parts perform exact feature CAS in the owning database.
/// No live provider activates them. Native proofs and settlement precede CAS.
final class PrivateFileManifest {
  PrivateFileManifest({
    required AppDatabase database,
    required this.owner,
    required SecureStorageService bootstrap,
  }) : _db = database,
       _bootstrap = bootstrap {
    if (database.localDataIdentity != owner.identity ||
        bootstrap.localDataIdentity != owner.identity) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
  }
  final AppDatabase _db;
  final PrivateFileOperationOwner owner;
  final SecureStorageService _bootstrap;
  final Object _unlinkZoneKey = Object();

  /// Validates the actual original objects, never a namespace-only grant.
  // The same exact database/bootstrap/generation seal also mints the optional
  // typed workspace backend. Mutation DTOs and guards never grant this binding.
  void requireWorkspaceReaderBinding(
    Object database,
    Object storage,
    int generation,
  ) {
    owner.requirePublicationAdmission();
    if (!identical(database, _db) ||
        !identical(storage, _bootstrap) ||
        generation != owner.generation ||
        _db.localDataIdentity != owner.identity ||
        _bootstrap.localDataIdentity != owner.identity) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
  }

  Future<T> _run<T>(Future<T> Function() action) async {
    try {
      return await owner.runJournal(action);
    } on ArgumentError {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    } on FormatException {
      throw const PrivateFileException(AppErrorCode.privateFileManifestInvalid);
    } on StateError {
      throw const PrivateFileException(AppErrorCode.privateFileManifestInvalid);
    }
  }

  List<Variable> _variables(List<Object?> values) => [
    for (final value in values)
      if (value is int)
        Variable<int>(value)
      else
        Variable<String>(value as String?),
  ];
  Future<List<QueryRow>> _rows(String sql, List<Object?> values) async {
    owner.requireCurrent();
    final rows = await _db
        .customSelect(sql, variables: _variables(values))
        .get();
    owner.requireCurrent();
    return rows;
  }

  Future<int> _update(String sql, List<Object?> values) async {
    owner.requireCurrent();
    final changed = await _db.customUpdate(sql, variables: _variables(values));
    owner.requireCurrent();
    return changed;
  }

  Future<void> _statement(String sql, [List<Object?> values = const []]) async {
    owner.requireCurrent();
    await _db.customStatement(sql, values);
    owner.requireCurrent();
  }

  Future<String?> _readBootstrap() async {
    owner.requireCurrent();
    final value = await _bootstrap.readPrivateFileBootstrap();
    owner.requireCurrent();
    return value;
  }

  Future<void> _persistBootstrap(String value) async {
    owner.requireCurrent();
    await _bootstrap.writePrivateFileBootstrap(value);
    owner.requireCurrent();
  }

  Future<void> _deleteBootstrap() async {
    owner.requireCurrent();
    await _bootstrap.deletePrivateFileBootstrap();
    owner.requireCurrent();
  }

  void _id(String value) {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(value)) {
      throw ArgumentError('Invalid private file ID');
    }
  }

  Future<T> _transaction<T>(Future<T> Function() action) =>
      _db.transaction(() async {
        owner.requireCurrent();
        final result = await action();
        owner.requireCurrent();
        return result;
      });
  Future<QueryRow> _operation(String id) async {
    _id(id);
    final rows = await _rows(
      'SELECT * FROM private_file_operations WHERE owner_namespace = ? AND operation_id = ?',
      [owner.namespace, id],
    );
    if (rows.length != 1) {
      throw StateError('Private file operation unavailable');
    }
    final row = rows.single;
    if (row.read<String>('process_nonce') != owner.processNonce ||
        row.read<int>('graph_generation') != owner.generation) {
      throw StateError('Private file operation authority changed');
    }
    return row;
  }

  /// Future object tags remain a typed recovery obligation, never readiness.
  Future<void> requireKnownObjectFormats() => _run(() async {
    final rows = await _rows(
      'SELECT '
      'EXISTS(SELECT 1 FROM private_file_objects WHERE owner_namespace=? AND format_version!=1) future_format, '
      'EXISTS(SELECT 1 FROM private_file_objects WHERE owner_namespace=? AND key_id!=1) future_key',
      [owner.namespace, owner.namespace],
    );
    owner.requireCurrent();
    if (rows.single.read<int>('future_format') != 0) {
      throw const PrivateFileException(
        AppErrorCode.privateFileFormatUnsupported,
      );
    }
    if (rows.single.read<int>('future_key') != 0) {
      throw const PrivateFileException(AppErrorCode.privateFileKeyUnavailable);
    }
  });

  /// Actual pending SQL/secure-store obligations, independent of live objects.
  Future<bool> hasUnsettledPrivateWork() => _run(() async {
    owner.requireCurrent();
    final bootstrap = await _readBootstrap();
    owner.requireCurrent();
    final rows = await _rows(
      "SELECT EXISTS(SELECT 1 FROM private_file_operations WHERE owner_namespace = ? "
      "AND phase NOT IN ('done','aborted')) "
      "OR EXISTS(SELECT 1 FROM private_file_leases WHERE owner_namespace = ? "
      "AND state != 'closed') "
      "OR EXISTS(SELECT 1 FROM private_file_objects WHERE owner_namespace = ? "
      "AND state = 'deletePending') AS debt",
      [owner.namespace, owner.namespace, owner.namespace],
    );
    owner.requireCurrent();
    return bootstrap != null || rows.single.read<int>('debt') != 0;
  });

  /// Scalar debt probe before key access or recovery can touch any bytes.
  /// Legacy references alone do not require an encrypted object key.
  Future<bool> hasPrivateDataOrDebt() => _run(() async {
    owner.requireCurrent();
    final bootstrap = await _readBootstrap();
    owner.requireCurrent();
    final rows = await _rows(
      "SELECT EXISTS(SELECT 1 FROM private_file_objects WHERE owner_namespace = ?) "
      "OR EXISTS(SELECT 1 FROM private_file_operations WHERE owner_namespace = ? "
      "AND phase NOT IN ('done','aborted')) "
      "OR EXISTS(SELECT 1 FROM private_file_leases WHERE owner_namespace = ? "
      "AND state != 'closed') AS debt",
      [owner.namespace, owner.namespace, owner.namespace],
    );
    owner.requireCurrent();
    return bootstrap != null || rows.single.read<int>('debt') != 0;
  });

  Future<void> registerLegacyReference({
    required String referenceId,
    required String kind,
    required String entityId,
    required String slot,
    required String locator,
    required String fingerprint,
  }) => _run(
    () => _transaction(() async {
      for (final value in [referenceId, kind, entityId, slot]) {
        _id(value);
      }
      if (locator.isEmpty || fingerprint.isEmpty) {
        throw ArgumentError('Missing private file source identity');
      }
      await _statement(
        'INSERT INTO private_file_references (owner_namespace,reference_id,owner_kind,entity_id,slot,legacy_locator,source_fingerprint) VALUES (?,?,?,?,?,?,?)',
        [
          owner.namespace,
          referenceId,
          kind,
          entityId,
          slot,
          locator,
          fingerprint,
        ],
      );
    }),
  );

  /// Prewrites opaque bootstrap ownership before creating the SQL journal.
  /// A failed plan removes its own bootstrap after SQL rollback.
  Future<void> plan({
    required String operationId,
    required String objectId,
    required int revision,
    required int logicalLength,
    String? referenceId,
  }) => _run(() async {
    _id(operationId);
    _id(objectId);
    if (referenceId != null) _id(referenceId);
    if (revision < 0 ||
        logicalLength < 0 ||
        logicalLength > PrivateFileBinding.maximumLength) {
      throw ArgumentError('Invalid private file revision');
    }
    final pending = await _rows(
      "SELECT operation_id FROM private_file_operations WHERE owner_namespace = ? AND phase NOT IN ('done','aborted') LIMIT 1",
      [owner.namespace],
    );
    if (pending.isNotEmpty || await _readBootstrap() != null) {
      throw StateError('Private file recovery required');
    }
    final record = jsonEncode({
      'version': 1,
      'owner': owner.namespace,
      'operation': operationId,
    });
    try {
      await _persistBootstrap(record);
      if (await _readBootstrap() != record) {
        throw StateError('Private file bootstrap was not durable');
      }
      await _transaction(() async {
        String? locator;
        String? fingerprint;
        int? version;
        final aliases = <Map<String, Object?>>[];
        if (referenceId != null) {
          final rows = await _rows(
            "SELECT * FROM private_file_references WHERE owner_namespace = ? AND reference_id = ? AND storage_kind = 'legacy'",
            [owner.namespace, referenceId],
          );
          if (rows.length != 1) {
            throw StateError('Private file source reference changed');
          }
          final source = rows.single;
          locator = source.read<String>('legacy_locator');
          fingerprint = source.read<String>('source_fingerprint');
          version = source.read<int>('reference_version');
          final all = await _rows(
            "SELECT reference_id,reference_version,source_fingerprint FROM private_file_references WHERE owner_namespace = ? AND storage_kind = 'legacy' AND legacy_locator = ? ORDER BY reference_id",
            [owner.namespace, locator],
          );
          for (final alias in all) {
            if (alias.read<String>('source_fingerprint') != fingerprint) {
              throw StateError('Private file aliases disagree');
            }
            aliases.add({
              'id': alias.read<String>('reference_id'),
              'version': alias.read<int>('reference_version'),
              'fingerprint': fingerprint,
            });
          }
        }
        // A settled abort is retained until this exact target is retried.
        // The new bootstrap and this replacement commit together in SQL.
        final borrowed = await _rows(
          "SELECT l.lease_id FROM private_file_leases l JOIN private_file_operations o ON o.owner_namespace = l.owner_namespace AND o.operation_id = l.operation_id WHERE o.owner_namespace = ? AND o.target_object_id = ? AND o.target_revision = ? AND o.phase = 'aborted' AND (l.kind != 'producer' OR l.state != 'closed') LIMIT 1",
          [owner.namespace, objectId, revision],
        );
        if (borrowed.isNotEmpty) {
          throw StateError('Private file retry still leased');
        }
        await _statement(
          "DELETE FROM private_file_leases WHERE owner_namespace = ? AND kind = 'producer' AND state = 'closed' AND operation_id IN (SELECT operation_id FROM private_file_operations WHERE owner_namespace = ? AND target_object_id = ? AND target_revision = ? AND phase = 'aborted')",
          [owner.namespace, owner.namespace, objectId, revision],
        );
        await _statement(
          "DELETE FROM private_file_operations WHERE owner_namespace = ? AND target_object_id = ? AND target_revision = ? AND phase = 'aborted'",
          [owner.namespace, objectId, revision],
        );
        await _statement(
          "DELETE FROM private_file_objects WHERE owner_namespace = ? AND object_id = ? AND revision = ? AND state IN ('planned','verified') AND NOT EXISTS (SELECT 1 FROM private_file_references WHERE owner_namespace = ? AND object_id = ? AND revision = ?)",
          [
            owner.namespace,
            objectId,
            revision,
            owner.namespace,
            objectId,
            revision,
          ],
        );
        await _statement(
          'INSERT INTO private_file_objects (owner_namespace,object_id,revision,logical_length) VALUES (?,?,?,?)',
          [owner.namespace, objectId, revision, logicalLength],
        );
        await _statement(
          'INSERT INTO private_file_operations (owner_namespace,operation_id,process_nonce,graph_generation,kind,reference_id,expected_reference_version,source_fingerprint,source_locator,expected_references_json,target_object_id,target_revision) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
          [
            owner.namespace,
            operationId,
            owner.processNonce,
            owner.generation,
            referenceId == null ? 'put' : 'migrate',
            referenceId,
            version,
            fingerprint,
            locator,
            jsonEncode(aliases),
            objectId,
            revision,
          ],
        );
      });
    } catch (error, stackTrace) {
      if (await _readBootstrap() == record) {
        await _clearBootstrap();
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  });

  /// Recovery requires a newly acquired OS owner. Missing or disagreeing
  /// journals stop recovery; neither clock age nor a PID can grant authority.
  Future<PrivateFilePendingOperation?> recoverPending() => _run(
    () => _transaction(() async {
      final raw = await _readBootstrap();
      final bootstrapIds = _bootstrapIds(raw);
      if (_isComposite(raw)) {
        final pool = await _compositePool(raw!);
        // Do not adopt its nonce or infer native retirement from this list.
        return PrivateFilePendingOperation(
          pool.cleanup,
          pool.operation.read<String>('phase'),
          kind: 'objectRetirement',
        );
      }
      if (bootstrapIds.length == 1) {
        final root = await _rows(
          "SELECT * FROM private_file_operations WHERE owner_namespace = ? AND operation_id = ? AND kind = 'migrationGroup'",
          [owner.namespace, bootstrapIds.single],
        );
        if (root.isNotEmpty) {
          return _recoverMigrationGroupRoot(root.single);
        }
      }
      final rows = await _rows(
        "SELECT * FROM private_file_operations WHERE owner_namespace = ? AND phase NOT IN ('done','aborted') LIMIT 2",
        [owner.namespace],
      );
      if (raw == null) {
        if (rows.isEmpty) return null;
        if (rows.length != 1) {
          throw StateError('Private file journals disagree');
        }
        final orphan = rows.single;
        final id = orphan.read<String>('operation_id');
        if (!const ['put', 'migrate'].contains(orphan.read<String>('kind'))) {
          throw StateError('Private file consumer bootstrap missing');
        }
        await _recoverProducerLeases(orphan);
        await _update(
          'UPDATE private_file_operations SET process_nonce = ?, graph_generation = ? WHERE owner_namespace = ? AND operation_id = ?',
          [owner.processNonce, owner.generation, owner.namespace, id],
        );
        return PrivateFilePendingOperation(id, orphan.read<String>('phase'));
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic> ||
          decoded.length != 3 ||
          !const [1, 3].contains(decoded['version']) ||
          decoded['owner'] != owner.namespace ||
          decoded['operation'] is! String) {
        throw const FormatException('Invalid private file bootstrap');
      }
      final id = decoded['operation'] as String;
      _id(id);
      if (rows.any((row) => row.read<String>('operation_id') != id)) {
        throw StateError('Private file journals disagree');
      }
      final match = await _rows(
        'SELECT * FROM private_file_operations WHERE owner_namespace = ? AND operation_id = ?',
        [owner.namespace, id],
      );
      if (decoded['version'] == 3) {
        // Prepared ciphertext never enters v1's generic orphan-temp cleanup.
        // Missing/foreign SQL is durable recovery debt, not unlink authority.
        PrivateFileLocator.fromReferenceId(id);
        if (match.length != 1 ||
            !const [
              'preparedPublication',
              'preparedWorkspacePublication',
            ].contains(match.single.read<String>('kind'))) {
          throw StateError('Prepared publication journal missing');
        }
        _validatePreparedJournal(match.single);
      }
      if (match.isEmpty) return PrivateFilePendingOperation(id, null);
      if (!const [
        'put',
        'migrate',
        'preparedPublication',
        'preparedWorkspacePublication',
      ].contains(match.single.read<String>('kind'))) {
        throw StateError('Private file producer bootstrap disagrees');
      }
      if (const [
        'preparedPublication',
        'preparedWorkspacePublication',
      ].contains(match.single.read<String>('kind'))) {
        if (decoded['version'] != 3) {
          throw StateError('Prepared publication bootstrap disagrees');
        }
        _validatePreparedJournal(match.single);
      }
      await _recoverProducerLeases(match.single);
      await _update(
        'UPDATE private_file_operations SET process_nonce = ?, graph_generation = ? WHERE owner_namespace = ? AND operation_id = ?',
        [owner.processNonce, owner.generation, owner.namespace, id],
      );
      return PrivateFilePendingOperation(
        id,
        match.single.read<String>('phase'),
      );
    }),
  );

  Future<QueryRow> _producerOperation(String id) async {
    final operation = await _operation(id);
    if (!const [
      'put',
      'migrate',
      'migrationGroup',
      'preparedPublication',
      'preparedWorkspacePublication',
    ].contains(operation.read<String>('kind'))) {
      throw StateError('Private file operation is not a producer');
    }
    if (const [
      'preparedPublication',
      'preparedWorkspacePublication',
    ].contains(operation.read<String>('kind'))) {
      _validatePreparedJournal(operation);
    }
    return operation;
  }

  Future<void> _recoverProducerLeases(QueryRow operation) async {
    final id = operation.read<String>('operation_id');
    final rows = await _rows(
      "SELECT * FROM private_file_leases WHERE owner_namespace = ? AND operation_id = ? AND state != 'closed' LIMIT 2",
      [owner.namespace, id],
    );
    if (rows.isEmpty) return;
    if (rows.length != 1 ||
        rows.single.read<String>('kind') != 'producer' ||
        rows.single.read<String>('lease_id') != 'producer_$id' ||
        operation.read<String>('process_nonce') == owner.processNonce) {
      throw StateError('Private file producer retirement not proven');
    }
    final lease = rows.single;
    if (lease.read<String>('process_nonce') !=
            operation.read<String>('process_nonce') ||
        lease.read<int>('graph_generation') !=
            operation.read<int>('graph_generation')) {
      throw StateError('Private file producer lease disagrees');
    }
    final changed = await _update(
      "UPDATE private_file_leases SET state = 'closed',process_nonce = ?,graph_generation = ? WHERE owner_namespace = ? AND lease_id = ? AND operation_id = ? AND process_nonce = ? AND graph_generation = ? AND state = ?",
      [
        owner.processNonce,
        owner.generation,
        owner.namespace,
        lease.read<String>('lease_id'),
        id,
        lease.read<String>('process_nonce'),
        lease.read<int>('graph_generation'),
        lease.read<String>('state'),
      ],
    );
    if (changed != 1) {
      throw StateError('Private file producer recovery changed');
    }
  }

  Future<void> _transition(String id, String from, String to) async {
    await _producerOperation(id);
    final changed = await _update(
      'UPDATE private_file_operations SET phase = ?, updated_at = unixepoch() WHERE owner_namespace = ? AND operation_id = ? AND process_nonce = ? AND graph_generation = ? AND phase = ?',
      [to, owner.namespace, id, owner.processNonce, owner.generation, from],
    );
    if (changed != 1) throw StateError('Private file operation state changed');
  }

  Future<void> markWritten(String id) => _run(
    () => _transaction(() async {
      await _operation(id);
      await _transition(id, 'planned', 'written');
    }),
  );

  Future<void> markVerified(
    String id, {
    required String logicalSha256,
    required String ciphertextSha256,
    required int ciphertextLength,
  }) => _run(
    () => _transaction(() async {
      final hash = RegExp(r'^[0-9a-f]{64}$');
      if (!hash.hasMatch(logicalSha256) ||
          !hash.hasMatch(ciphertextSha256) ||
          ciphertextLength < 128) {
        throw ArgumentError('Invalid private file proof');
      }
      final row = await _operation(id);
      await _transition(id, 'written', 'verified');
      final changed = await _update(
        "UPDATE private_file_objects SET state = 'verified', logical_sha256 = ?, ciphertext_sha256 = ?, ciphertext_length = ?, updated_at = unixepoch() WHERE owner_namespace = ? AND object_id = ? AND revision = ? AND state = 'planned'",
        [
          logicalSha256,
          ciphertextSha256,
          ciphertextLength,
          owner.namespace,
          row.read<String>('target_object_id'),
          row.read<int>('target_revision'),
        ],
      );
      if (changed != 1) throw StateError('Private file object state changed');
    }),
  );

  /// Switches every captured alias together, rejecting added/edited aliases.
  /// Leaves existing feature filePath columns unchanged.
  Future<void> commitReferences(String id) => _run(
    () => _transaction(() async {
      final row = await _operation(id);
      if (const [
        'migrationGroup',
        'preparedPublication',
        'preparedWorkspacePublication',
      ].contains(row.read<String>('kind'))) {
        throw StateError('Alias group requires exact feature publication');
      }
      final expected =
          jsonDecode(row.read<String>('expected_references_json')) as List;
      final locator = row.readNullable<String>('source_locator');
      if (locator != null) {
        final current = await _rows(
          "SELECT reference_id,reference_version,source_fingerprint FROM private_file_references WHERE owner_namespace = ? AND storage_kind = 'legacy' AND legacy_locator = ? ORDER BY reference_id",
          [owner.namespace, locator],
        );
        final actual = [
          for (final alias in current)
            {
              'id': alias.read<String>('reference_id'),
              'version': alias.read<int>('reference_version'),
              'fingerprint': alias.read<String>('source_fingerprint'),
            },
        ];
        if (jsonEncode(actual) != jsonEncode(expected)) {
          throw StateError('Private file source aliases changed');
        }
      }
      await _transition(id, 'verified', 'committed');
      final objectId = row.read<String>('target_object_id');
      final revision = row.read<int>('target_revision');
      final changed = await _update(
        "UPDATE private_file_objects SET state = 'live', updated_at = unixepoch() WHERE owner_namespace = ? AND object_id = ? AND revision = ? AND state = 'verified'",
        [owner.namespace, objectId, revision],
      );
      if (changed != 1) throw StateError('Private file object is not verified');
      for (final alias in expected) {
        final changed = await _update(
          "UPDATE private_file_references SET storage_kind = 'private', legacy_locator = NULL, object_id = ?, revision = ?, reference_version = reference_version + 1, updated_at = unixepoch() WHERE owner_namespace = ? AND reference_id = ? AND reference_version = ? AND source_fingerprint = ? AND storage_kind = 'legacy'",
          [
            objectId,
            revision,
            owner.namespace,
            alias['id'],
            alias['version'],
            alias['fingerprint'],
          ],
        );
        if (changed != 1) {
          throw StateError('Private file reference state changed');
        }
      }
    }),
  );

  Future<void> markDeletePending(String id) => _run(
    () => _transaction(() async {
      await _operation(id);
      await _transition(id, 'committed', 'deletePending');
    }),
  );

  Future<void> finish(String id) => _run(() async {
    await _transaction(() async {
      final operation = await _producerOperation(id);
      // Every actual producer must settle before publication cleanup. Restored
      // or foreign leases do not become this operation's authority.
      final leases = await _rows(
        "SELECT lease_id FROM private_file_leases WHERE owner_namespace = ? AND operation_id = ? AND state != 'closed'",
        [owner.namespace, id],
      );
      if (leases.isNotEmpty) {
        throw StateError('Private file leases still owned');
      }
      if (operation.read<String>('phase') != 'done') {
        await _transition(id, 'deletePending', 'done');
      }
    });
    await _removeBootstrap(id);
  });

  Future<PrivateFileTarget> pendingTarget(String id) => _run(() async {
    owner.requireCurrent();
    final operation = await _producerOperation(id);
    final rows = await _rows(
      'SELECT * FROM private_file_objects WHERE owner_namespace = ? AND object_id = ? AND revision = ?',
      [
        owner.namespace,
        operation.read<String>('target_object_id'),
        operation.read<int>('target_revision'),
      ],
    );
    if (rows.length != 1) throw StateError('Private file target unavailable');
    return _target(rows.single);
  });

  Future<PrivateFileTarget?> liveTarget(
    PrivateFileBinding binding,
  ) => _run(() async {
    owner.requireCurrent();
    if (binding.owner != owner.identity) {
      throw StateError('Private file owner mismatch');
    }
    final rows = await _rows(
      "SELECT * FROM private_file_objects WHERE owner_namespace = ? AND object_id = ? AND revision = ? AND state = 'live'",
      [owner.namespace, binding.objectId, binding.revision],
    );
    if (rows.isEmpty) return null;
    final target = _target(rows.single);
    if (target.binding.logicalLength != binding.logicalLength) {
      throw StateError('Private file binding changed');
    }
    return target;
  });

  PrivateFileTarget _target(QueryRow row) => PrivateFileTarget(
    PrivateFileBinding(
      owner: owner.identity,
      objectId: row.read<String>('object_id'),
      revision: row.read<int>('revision'),
      logicalLength: row.read<int>('logical_length'),
    ),
    row.readNullable<String>('logical_sha256') == null
        ? null
        : PrivateFileProof(
            logicalSha256: row.read<String>('logical_sha256'),
            ciphertextSha256: row.read<String>('ciphertext_sha256'),
            ciphertextLength: row.read<int>('ciphertext_length'),
          ),
    formatVersion: row.read<int>('format_version'),
    keyId: row.read<int>('key_id'),
  );

  /// Preserve the failed precommit attempt until its file cleanup settles.
  Future<void> markAbortPending(String id, String failureCode) => _run(
    () => _transaction(() async {
      final operation = await _producerOperation(id);
      if (!const [
        'planned',
        'written',
        'verified',
      ].contains(operation.read<String>('phase'))) {
        throw StateError('Private file operation cannot abort');
      }
      final changed = await _update(
        "UPDATE private_file_operations SET phase = 'abortPending', failure_code = ?, updated_at = unixepoch() WHERE owner_namespace = ? AND operation_id = ? AND process_nonce = ? AND graph_generation = ? AND phase = ?",
        [
          failureCode,
          owner.namespace,
          id,
          owner.processNonce,
          owner.generation,
          operation.read<String>('phase'),
        ],
      );
      if (changed != 1) throw StateError('Private file abort state changed');
    }),
  );

  /// Complete a recorded abort only after the caller has removed its bytes.
  Future<void> finishAbort(String id) => _run(() async {
    await _transaction(() async {
      final operation = await _producerOperation(id);
      if (operation.read<String>('phase') == 'abortPending') {
        final leases = await _rows(
          "SELECT lease_id FROM private_file_leases WHERE owner_namespace = ? AND operation_id = ? AND state != 'closed'",
          [owner.namespace, id],
        );
        if (leases.isNotEmpty) {
          throw StateError('Private file leases still owned');
        }
        await _transition(id, 'abortPending', 'aborted');
      } else if (operation.read<String>('phase') != 'aborted') {
        throw StateError('Private file operation cannot finish abort');
      }
    });
    await _removeBootstrap(id);
  });

  /// Keep the committed phase so a new owner can resume cleanup.
  Future<void> recordCommittedFailure(String id, String failureCode) => _run(
    () => _transaction(() async {
      final operation = await _producerOperation(id);
      if (!const [
        'committed',
        'deletePending',
        'done',
      ].contains(operation.read<String>('phase'))) {
        throw StateError('Private file operation is not committed');
      }
      await _update(
        'UPDATE private_file_operations SET failure_code = ?, updated_at = unixepoch() WHERE owner_namespace = ? AND operation_id = ? AND process_nonce = ? AND graph_generation = ?',
        [
          failureCode,
          owner.namespace,
          id,
          owner.processNonce,
          owner.generation,
        ],
      );
    }),
  );

  /// Abort an uncommitted operation after its caller has cleaned file bytes.
  Future<void> rollBack(String id) async {
    await markAbortPending(id, AppErrorCode.privateFileManifestInvalid);
    await finishAbort(id);
  }

  Future<void> clearBootstrap() => _run(() async {
    final raw = await _readBootstrap();
    if (_isComposite(raw)) {
      throw StateError('Composite cleanup requires exact native result');
    }
    final ids = _bootstrapIds(raw);
    final pending = await _rows(
      "SELECT operation_id FROM private_file_operations WHERE owner_namespace = ? AND phase NOT IN ('done','aborted') LIMIT 1",
      [owner.namespace],
    );
    if (ids.length > 1 || pending.isNotEmpty) {
      throw StateError('Private file bootstrap still owns work');
    }
    await _clearBootstrap();
  });

  Future<void> _clearBootstrap() async {
    owner.requireCurrent();
    await _deleteBootstrap();
    if (await _readBootstrap() != null) {
      throw StateError('Private file bootstrap cleanup pending');
    }
  }

  static const maximumConsumerLeases = 8;
  static const _consumerKinds = ['readStream', 'readPath'];

  List<String> _bootstrapIds(String? raw, {bool allowLegacy = true}) {
    if (raw == null) return [];
    if (raw.length > 8192 || utf8.encode(raw).length > 8192) {
      throw const FormatException('Private file bootstrap is too large');
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic> ||
        decoded.length != 3 ||
        decoded['owner'] != owner.namespace) {
      throw const FormatException('Invalid private file bootstrap');
    }
    if (decoded['version'] == 1 &&
        allowLegacy &&
        decoded['operation'] is String) {
      final id = decoded['operation'] as String;
      _id(id);
      return [id];
    }
    if (decoded['version'] == 3 &&
        allowLegacy &&
        decoded['operation'] is String) {
      // Strict bounded single prepared owner, disjoint from v1 orphan cleanup
      // and v2 read admission. Matching SQL is required by recoverPending.
      final id = PrivateFileLocator.fromReferenceId(
        decoded['operation'] as String,
      ).referenceId;
      return [id];
    }
    final values = decoded['operations'];
    if (!const [2, 4].contains(decoded['version']) ||
        values is! List ||
        values.isEmpty ||
        values.length >
            maximumConsumerLeases + (decoded['version'] == 4 ? 1 : 0) ||
        values.any((id) => id is! String)) {
      throw const FormatException('Invalid private file bootstrap');
    }
    final ids = values.cast<String>().toList();
    for (final id in ids) {
      _id(id);
      if (decoded['version'] == 4) PrivateFileLocator.fromReferenceId(id);
    }
    if (ids.toSet().length != ids.length) {
      throw const FormatException('Duplicate private file bootstrap operation');
    }
    return ids;
  }

  String _consumerBootstrap(List<String> ids) {
    final sorted = [...ids]..sort();
    return jsonEncode({
      'version': 2,
      'owner': owner.namespace,
      'operations': sorted,
    });
  }

  Future<void> _writeBootstrap(String text) async {
    await _persistBootstrap(text);
    if (await _readBootstrap() != text) {
      throw StateError('Private file bootstrap was not durable');
    }
  }

  Future<void> _removeBootstrap(String id) async {
    final raw = await _readBootstrap();
    if (_isComposite(raw)) {
      await _removeCompositeBootstrap(raw!, id);
      return;
    }
    final pending = await _rows(
      "SELECT operation_id FROM private_file_operations WHERE owner_namespace = ? AND phase NOT IN ('done','aborted') LIMIT 9",
      [owner.namespace],
    );
    if (raw == null) {
      // Preserve conservative v1 recovery of its exact SQL-only producer. A
      // missing v2 consumer journal never becomes new cleanup authority.
      final operation = await _producerOperation(id);
      if (!const [
            'done',
            'aborted',
          ].contains(operation.read<String>('phase')) ||
          pending.any((row) => row.read<String>('operation_id') != id)) {
        throw StateError('Private file bootstrap authority changed');
      }
      return;
    }
    final ids = _bootstrapIds(raw);
    if (!ids.remove(id)) {
      throw StateError('Private file bootstrap authority changed');
    }
    if (pending.any(
      (row) =>
          row.read<String>('operation_id') != id &&
          !ids.contains(row.read<String>('operation_id')),
    )) {
      throw StateError('Private file bootstrap omits owned work');
    }
    if (ids.isEmpty) {
      await _clearBootstrap();
    } else {
      await _writeBootstrap(_consumerBootstrap(ids));
    }
  }

  /// Prewrites an independent operation referring to the EXISTING live object.
  /// Planned SQL lease fences remove during full native verification. Only
  /// activation following that verification can publish a verified read/path.
  Future<PrivateFileConsumerLease> beginConsumer({
    required String operationId,
    required PrivateFileBinding binding,
    required bool pathConsumer,
  }) => _beginConsumer(
    operationId: operationId,
    binding: binding,
    pathConsumer: pathConsumer,
  );

  Future<QueryRow> _consumer(PrivateFileConsumerLease lease) async {
    if (lease.slot < 0 ||
        lease.slot >= maximumConsumerLeases ||
        lease.leaseId != 'consumer_${lease.slot}_${lease.operationId}' ||
        lease.binding.owner != owner.identity ||
        lease.processNonce != owner.processNonce ||
        lease.generation != owner.generation) {
      throw StateError('Private file consumer authority changed');
    }
    final operation = await _operation(lease.operationId);
    if (!_consumerKinds.contains(operation.read<String>('kind')) ||
        operation.read<String>('kind') != lease.kind ||
        operation.read<String>('target_object_id') != lease.binding.objectId ||
        operation.read<int>('target_revision') != lease.binding.revision) {
      throw StateError('Private file consumer target changed');
    }
    final rows = await _rows(
      "SELECT * FROM private_file_leases WHERE owner_namespace = ? AND lease_id = ? AND operation_id = ? AND object_id = ? AND revision = ? AND process_nonce = ? AND graph_generation = ? AND kind = 'consumer'",
      [
        owner.namespace,
        lease.leaseId,
        lease.operationId,
        lease.binding.objectId,
        lease.binding.revision,
        owner.processNonce,
        owner.generation,
      ],
    );
    if (rows.length != 1) {
      throw StateError('Private file consumer lease changed');
    }
    return rows.single;
  }

  Future<void> activateConsumer(
    PrivateFileConsumerLease lease,
    PrivateFileProof proof,
  ) => _run(
    () => _transaction(() async {
      final row = await _consumer(lease);
      if (row.read<String>('state') != 'planned') {
        throw StateError('Private file consumer not planned');
      }
      final target = await _rows(
        "SELECT * FROM private_file_objects WHERE owner_namespace = ? AND object_id = ? AND revision = ? AND state = 'live'",
        [owner.namespace, lease.binding.objectId, lease.binding.revision],
      );
      if (target.length != 1 ||
          target.single.read<int>('logical_length') !=
              lease.binding.logicalLength ||
          target.single.read<String>('logical_sha256') != proof.logicalSha256 ||
          target.single.read<String>('ciphertext_sha256') !=
              proof.ciphertextSha256 ||
          target.single.read<int>('ciphertext_length') !=
              proof.ciphertextLength) {
        throw StateError('Private file consumer proof changed');
      }
      final changedLease = await _update(
        "UPDATE private_file_leases SET state = 'active' WHERE owner_namespace = ? AND lease_id = ? AND operation_id = ? AND process_nonce = ? AND graph_generation = ? AND state = 'planned'",
        [
          owner.namespace,
          lease.leaseId,
          lease.operationId,
          owner.processNonce,
          owner.generation,
        ],
      );
      final changedOperation = await _update(
        "UPDATE private_file_operations SET phase = 'committed' WHERE owner_namespace = ? AND operation_id = ? AND process_nonce = ? AND graph_generation = ? AND phase = 'planned'",
        [
          owner.namespace,
          lease.operationId,
          owner.processNonce,
          owner.generation,
        ],
      );
      if (changedLease != 1 || changedOperation != 1) {
        throw StateError('Private file consumer activation changed');
      }
    }),
  );

  /// Retain explicit cleanup debt before actual native retirement/unlink.
  Future<void> consumerCleanupPending(PrivateFileConsumerLease lease) => _run(
    () => _transaction(() async {
      final row = await _consumer(lease);
      if (row.read<String>('state') == 'closed') return;
      final changedLease = await _update(
        "UPDATE private_file_leases SET state = 'cleanupPending' WHERE owner_namespace = ? AND lease_id = ? AND operation_id = ? AND process_nonce = ? AND graph_generation = ? AND state = ?",
        [
          owner.namespace,
          lease.leaseId,
          lease.operationId,
          owner.processNonce,
          owner.generation,
          row.read<String>('state'),
        ],
      );
      final changedOperation = await _update(
        "UPDATE private_file_operations SET phase = 'deletePending' WHERE owner_namespace = ? AND operation_id = ? AND process_nonce = ? AND graph_generation = ? AND phase IN ('planned','committed','deletePending')",
        [
          owner.namespace,
          lease.operationId,
          owner.processNonce,
          owner.generation,
        ],
      );
      if (changedLease != 1 || changedOperation != 1) {
        throw StateError('Private file consumer cleanup changed');
      }
    }),
  );

  /// Caller supplies positively settled native resources and exact cleanup.
  Future<void> finishConsumer(PrivateFileConsumerLease lease) => _run(() async {
    await _transaction(() async {
      final row = await _consumer(lease);
      if (!const [
        'cleanupPending',
        'closed',
      ].contains(row.read<String>('state'))) {
        throw StateError('Private file consumer cleanup not admitted');
      }
      final changedLease = await _update(
        "UPDATE private_file_leases SET state = 'closed' WHERE owner_namespace = ? AND lease_id = ? AND operation_id = ? AND process_nonce = ? AND graph_generation = ? AND state = ?",
        [
          owner.namespace,
          lease.leaseId,
          lease.operationId,
          owner.processNonce,
          owner.generation,
          row.read<String>('state'),
        ],
      );
      final changedOperation = await _update(
        "UPDATE private_file_operations SET phase = 'done' WHERE owner_namespace = ? AND operation_id = ? AND process_nonce = ? AND graph_generation = ? AND phase IN ('deletePending','done')",
        [
          owner.namespace,
          lease.operationId,
          owner.processNonce,
          owner.generation,
        ],
      );
      if (changedLease != 1 || changedOperation != 1) {
        throw StateError('Private file consumer settlement changed');
      }
    });
    await _removeBootstrap(lease.operationId);
  });

  Future<void> beginProducer(String id) => _run(
    () => _transaction(() async {
      final operation = await _producerOperation(id);
      if (operation.read<String>('phase') != 'planned') {
        throw StateError('Private file producer not planned');
      }
      final leaseId = 'producer_$id';
      _id(leaseId);
      await _statement(
        "INSERT INTO private_file_leases (owner_namespace,lease_id,operation_id,object_id,revision,process_nonce,graph_generation,kind) VALUES (?,?,?,?,?,?,?,'producer')",
        [
          owner.namespace,
          leaseId,
          id,
          operation.read<String>('target_object_id'),
          operation.read<int>('target_revision'),
          owner.processNonce,
          owner.generation,
        ],
      );
    }),
  );

  Future<void> activateProducer(String id) =>
      _producerLeaseState(id, 'planned', 'active');
  Future<void> _producerLeaseState(String id, String from, String to) => _run(
    () => _transaction(() async {
      final operation = await _producerOperation(id);
      final changed = await _update(
        "UPDATE private_file_leases SET state = ? WHERE owner_namespace = ? AND lease_id = ? AND operation_id = ? AND object_id = ? AND revision = ? AND process_nonce = ? AND graph_generation = ? AND kind = 'producer' AND state = ?",
        [
          to,
          owner.namespace,
          'producer_$id',
          id,
          operation.read<String>('target_object_id'),
          operation.read<int>('target_revision'),
          owner.processNonce,
          owner.generation,
          from,
        ],
      );
      if (changed != 1) throw StateError('Private file producer lease changed');
    }),
  );

  Future<void> closeProducer(String id) => _run(
    () => _transaction(() async {
      final operation = await _producerOperation(id);
      final rows = await _rows(
        "SELECT state FROM private_file_leases WHERE owner_namespace = ? AND lease_id = ? AND operation_id = ? AND object_id = ? AND revision = ? AND process_nonce = ? AND graph_generation = ? AND kind = 'producer'",
        [
          owner.namespace,
          'producer_$id',
          id,
          operation.read<String>('target_object_id'),
          operation.read<int>('target_revision'),
          owner.processNonce,
          owner.generation,
        ],
      );
      if (rows.length != 1) {
        throw StateError('Private file producer lease changed');
      }
      final state = rows.single.read<String>('state');
      if (state == 'closed') return;
      if (!const ['planned', 'active'].contains(state)) {
        throw StateError('Private file producer state invalid');
      }
      final changed = await _update(
        "UPDATE private_file_leases SET state = 'closed' WHERE owner_namespace = ? AND lease_id = ? AND process_nonce = ? AND graph_generation = ? AND state = ?",
        [
          owner.namespace,
          'producer_$id',
          owner.processNonce,
          owner.generation,
          state,
        ],
      );
      if (changed != 1) throw StateError('Private file producer close changed');
    }),
  );

  /// Bounded read-only recovery inventory; composite cleanup is not a consumer.
  Future<List<PrivateFileConsumerLease>> pendingConsumers() =>
      _run(_pendingConsumers);

  /// Immutable proof needed to authenticate ciphertext before orphan plaintext
  /// cleanup. Closed journal remnants can refer to a subsequently deleted row.
  Future<PrivateFileTarget> consumerTarget(
    PrivateFileBinding binding,
  ) => _run(() async {
    if (binding.owner != owner.identity) {
      throw StateError('Private file consumer owner changed');
    }
    final rows = await _rows(
      'SELECT * FROM private_file_objects WHERE owner_namespace = ? AND object_id = ? AND revision = ? AND logical_length = ?',
      [
        owner.namespace,
        binding.objectId,
        binding.revision,
        binding.logicalLength,
      ],
    );
    if (rows.length != 1) {
      throw StateError('Private file consumer target missing');
    }
    return _target(rows.single);
  });

  /// Caller first owns the exact native slot and proves any prior consumer has
  /// retired. This CAS then adopts only the observed tuple for cleanup, never a
  /// timer/PID-based lease steal. Immutable ciphertext remains referenced/live.
  Future<PrivateFileConsumerLease> adoptConsumerRetirement(
    PrivateFileConsumerLease lease,
  ) => _run(
    () => _transaction(() async {
      if (lease.binding.owner != owner.identity ||
          lease.slot < 0 ||
          lease.slot >= maximumConsumerLeases ||
          lease.leaseId != 'consumer_${lease.slot}_${lease.operationId}') {
        throw StateError('Private file consumer authority invalid');
      }
      final operation = await _rows(
        'SELECT phase FROM private_file_operations WHERE owner_namespace = ? AND operation_id = ? AND target_object_id = ? AND target_revision = ? AND process_nonce = ? AND graph_generation = ? AND kind = ?',
        [
          owner.namespace,
          lease.operationId,
          lease.binding.objectId,
          lease.binding.revision,
          lease.processNonce,
          lease.generation,
          lease.kind,
        ],
      );
      if (operation.length != 1 || !_consumerKinds.contains(lease.kind)) {
        throw StateError('Private file consumer operation changed');
      }
      final phase = operation.single.read<String>('phase');
      if (!const [
        'planned',
        'committed',
        'deletePending',
        'done',
      ].contains(phase)) {
        throw StateError('Private file consumer phase changed');
      }
      final changedLease = await _update(
        "UPDATE private_file_leases SET process_nonce = ?,graph_generation = ?,state = 'cleanupPending' WHERE owner_namespace = ? AND lease_id = ? AND operation_id = ? AND object_id = ? AND revision = ? AND process_nonce = ? AND graph_generation = ? AND kind = 'consumer' AND state = ?",
        [
          owner.processNonce,
          owner.generation,
          owner.namespace,
          lease.leaseId,
          lease.operationId,
          lease.binding.objectId,
          lease.binding.revision,
          lease.processNonce,
          lease.generation,
          lease.state,
        ],
      );
      final changedOperation = await _update(
        'UPDATE private_file_operations SET process_nonce = ?,graph_generation = ?,phase = ? WHERE owner_namespace = ? AND operation_id = ? AND process_nonce = ? AND graph_generation = ? AND phase = ?',
        [
          owner.processNonce,
          owner.generation,
          phase == 'done' ? 'done' : 'deletePending',
          owner.namespace,
          lease.operationId,
          lease.processNonce,
          lease.generation,
          phase,
        ],
      );
      if (changedLease != 1 || changedOperation != 1) {
        throw StateError('Private file consumer recovery changed');
      }
      return PrivateFileConsumerLease(
        operationId: lease.operationId,
        leaseId: lease.leaseId,
        slot: lease.slot,
        binding: lease.binding,
        kind: lease.kind,
        processNonce: owner.processNonce,
        generation: owner.generation,
        state: 'cleanupPending',
      );
    }),
  );

  /// Hide the row before its bytes are removed; a crash may leave an orphan,
  /// but cannot leave a live manifest entry pointing at a deleted file.
  Future<void> markRemoved(PrivateFileBinding binding) => _run(
    () => _transaction(() async {
      if (binding.owner != owner.identity) {
        throw StateError('Private file owner mismatch');
      }
      final references = await _rows(
        'SELECT reference_id FROM private_file_references WHERE owner_namespace = ? AND object_id = ? AND revision = ?',
        [owner.namespace, binding.objectId, binding.revision],
      );
      final leases = await _rows(
        "SELECT lease_id FROM private_file_leases WHERE owner_namespace = ? AND object_id = ? AND revision = ? AND state != 'closed' LIMIT 1",
        [owner.namespace, binding.objectId, binding.revision],
      );
      if (leases.isNotEmpty) throw StateError('Private file is still leased');
      if (references.isNotEmpty) {
        throw StateError('Private file still referenced');
      }
      final changed = await _update(
        "UPDATE private_file_objects SET state = 'deleted' WHERE owner_namespace = ? AND object_id = ? AND revision = ? AND logical_length = ? AND state = 'live'",
        [
          owner.namespace,
          binding.objectId,
          binding.revision,
          binding.logicalLength,
        ],
      );
      if (changed != 1) throw StateError('Private file not live');
    }),
  );

  Future<List<PrivateFileBinding>> deletedTargets() => _run(() async {
    owner.requireCurrent();
    final rows = await _rows(
      "SELECT * FROM private_file_objects o WHERE owner_namespace = ? AND state = 'deleted' AND NOT EXISTS (SELECT 1 FROM private_file_references r WHERE r.owner_namespace = o.owner_namespace AND r.object_id = o.object_id AND r.revision = o.revision) AND NOT EXISTS (SELECT 1 FROM private_file_leases l WHERE l.owner_namespace = o.owner_namespace AND l.object_id = o.object_id AND l.revision = o.revision AND l.state != 'closed')",
      [owner.namespace],
    );
    return [for (final row in rows) _target(row).binding];
  });
}
